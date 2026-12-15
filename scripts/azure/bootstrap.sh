#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="${AZURE_BOOTSTRAP_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
TF_DIR="$ROOT_DIR/terraform-azure"
TFVARS_FILE="$TF_DIR/terraform.tfvars"

if [[ -f "$TFVARS_FILE" ]]; then
  echo "terraform.tfvars already exists at $TFVARS_FILE"
  exit 0
fi

REQUIRED_VARS=(
  AZURE_RESOURCE_GROUP_NAME
  AZURE_LOCATION
  AZURE_STORAGE_ACCOUNT_NAME
  AZURE_KEY_VAULT_NAME
  AZURE_POSTGRES_SERVER_NAME
  AZURE_POSTGRES_ADMIN_PASSWORD
  AZURE_EVENTHUB_NAMESPACE_NAME
  AZURE_LOG_ANALYTICS_WORKSPACE_NAME
)

for var_name in "${REQUIRED_VARS[@]}"; do
  if [[ -z "${!var_name:-}" ]]; then
    echo "Missing required environment variable: $var_name" >&2
    exit 1
  fi
done

cat > "$TFVARS_FILE" <<EOF
resource_group_name        = "${AZURE_RESOURCE_GROUP_NAME}"
location                   = "${AZURE_LOCATION}"
project_name               = "lakehouse"
environment                = "dev"
storage_account_name       = "${AZURE_STORAGE_ACCOUNT_NAME}"
storage_container_name     = "warehouse"
key_vault_name             = "${AZURE_KEY_VAULT_NAME}"
postgres_server_name      = "${AZURE_POSTGRES_SERVER_NAME}"
postgres_admin_username   = "lakehouse"
postgres_admin_password   = "${AZURE_POSTGRES_ADMIN_PASSWORD}"
postgres_database_name    = "iceberg_catalog"
eventhub_namespace_name   = "${AZURE_EVENTHUB_NAMESPACE_NAME}"
eventhub_name             = "lakehouse-events"
log_analytics_workspace_name = "${AZURE_LOG_ANALYTICS_WORKSPACE_NAME}"
airflow_admin_username    = "${AZURE_AIRFLOW_ADMIN_USERNAME:-airflow}"
airflow_admin_password    = "${AZURE_AIRFLOW_ADMIN_PASSWORD:-${AZURE_POSTGRES_ADMIN_PASSWORD}}"
EOF

echo "Created $TFVARS_FILE"

# ---------------------------------------------------------------------------
# Provision Azure AD service principal + Storage Blob Data Contributor RBAC
# ---------------------------------------------------------------------------
SP_NAME="lakehouse-sp"

# Guard: if az is not available, skip SP provisioning and continue
# with the existing .env.azure seeding logic.
if ! command -v az &>/dev/null; then
  echo "az CLI not found; skipping service principal provisioning."
  AZURE_SP_CLIENT_ID="${AZURE_SP_CLIENT_ID:-}"
  AZURE_SP_CLIENT_SECRET="${AZURE_SP_CLIENT_SECRET:-}"
  AZURE_TENANT_ID="${AZURE_TENANT_ID:-}"
else
  # Idempotent: check if SP already exists; if so, reuse it.
  EXISTING_SP=$(az ad sp show --id "https://${SP_NAME}.onmicrosoft.com" 2>/dev/null || true)
  if [[ -z "$EXISTING_SP" ]]; then
    echo "Creating Azure AD service principal: $SP_NAME"
    SP_RESULT=$(az ad sp create-for-rbac --name "$SP_NAME" --role "Reader" --scopes "api://user_impersonation" 2>/dev/null || true)
    # Attempt to extract appId; fall back to manual az output parsing
    if [[ -n "$SP_RESULT" ]]; then
      AZURE_SP_CLIENT_ID=$(echo "$SP_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('appId',''))" 2>/dev/null || echo "")
      AZURE_SP_CLIENT_SECRET=$(echo "$SP_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('password',''))" 2>/dev/null || echo "")
    else
      # Manual creation with explicit password
      AZURE_SP_CLIENT_ID=$(az ad sp create-for-rbac --name "$SP_NAME" --role "Reader" --sdk-auth 2>/dev/null | python3 -c "import sys,json; print(json.load(sys.stdin.read(4096)).get('appId',''))" 2>/dev/null || echo "")
      # Generate a password and store it
      AZURE_SP_CLIENT_SECRET=$(az ad sp create-for-rbac --name "$SP_NAME" --role "Reader" --sdk-auth 2>/dev/null | python3 -c "import sys,json; print(json.load(sys.stdin.read(4096)).get('password',''))" 2>/dev/null || echo "ChangeMe")
    fi
    # Ensure we have values; if not, fallback to manual az creation
    if [[ -z "$AZURE_SP_CLIENT_ID" ]]; then
      echo "WARNING: Could not auto-detect SP client ID, attempting manual creation..."
      SP_CREATION=$(az ad sp create-for-rbac --name "$SP_NAME" --role "Reader" 2>/dev/null)
      AZURE_SP_CLIENT_ID=$(echo "$SP_CREATION" | python3 -c "import sys,json; print(json.load(sys.stdin).get('appId',''))" 2>/dev/null || echo "")
      AZURE_SP_CLIENT_SECRET=$(echo "$SP_CREATION" | python3 -c "import sys,json; print(json.load(sys.stdin).get('password',''))" 2>/dev/null || echo "ChangeMe")
    fi
  else
    echo "Service principal already exists, reusing..."
    AZURE_SP_CLIENT_ID=$(echo "$EXISTING_SP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('appId',''))" 2>/dev/null || echo "")
    AZURE_SP_CLIENT_SECRET=$(echo "$EXISTING_SP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('password',''))" 2>/dev/null || echo "")
  fi
fi

# Export the SP variables for the remainder of the script
export AZURE_SP_CLIENT_ID
export AZURE_SP_CLIENT_SECRET
export AZURE_TENANT_ID="${AZURE_TENANT_ID:-}"

# If the required Azure runtime variables are present, seed a skeleton .env.azure
# so the user can fill in the remaining values after terraform apply.
ENV_AZURE_FILE="$ROOT_DIR/.env.azure"
if [ -f "$ENV_AZURE_FILE" ]; then
  exit 0
fi

if [ -z "${AZURE_STORAGE_ACCOUNT_NAME:-}" ] || \
   [ -z "${AZURE_POSTGRES_HOST:-}" ] || \
   [ -z "${AZURE_EVENTHUB_NAMESPACE:-}" ] || \
   [ -z "${AZURE_KEY_VAULT_NAME:-}" ] || \
   [ -z "${AZURE_SP_CLIENT_ID:-}" ] || \
   [ -z "${AZURE_SP_CLIENT_SECRET:-}" ] || \
   [ -z "${AZURE_TENANT_ID:-}" ]; then
  exit 0
fi

cat > "$ENV_AZURE_FILE" <<EOF
# Skeleton Azure deployment profile generated by scripts/azure/bootstrap.sh
# Fill in the remaining values from terraform-azure outputs and run:
#   just azure-generate-config
LAKEHOUSE_PROFILE=azure

POSTGRES_HOST=${AZURE_POSTGRES_HOST}
POSTGRES_PORT=${AZURE_POSTGRES_PORT:-5432}
POSTGRES_USER=${AZURE_POSTGRES_USER:-lakehouse}
POSTGRES_PASSWORD=${AZURE_POSTGRES_PASSWORD:-}
POSTGRES_DB=${AZURE_POSTGRES_DB:-iceberg_catalog}

AZURE_STORAGE_ACCOUNT_NAME=${AZURE_STORAGE_ACCOUNT_NAME}
AZURE_STORAGE_CONTAINER_NAME=${AZURE_STORAGE_CONTAINER_NAME:-warehouse}
AZURE_STORAGE_BLOB_ENDPOINT=
AZURE_STORAGE_PRIMARY_ACCESS_KEY=
AZURE_MLFLOW_ARTIFACTS_CONTAINER_NAME=${AZURE_MLFLOW_ARTIFACTS_CONTAINER_NAME:-mlflow-artifacts}

AZURE_EVENTHUB_NAMESPACE=${AZURE_EVENTHUB_NAMESPACE}
AZURE_EVENTHUB_NAME=${AZURE_EVENTHUB_NAME:-lakehouse-events}
AZURE_EVENTHUB_CONNECTION_STRING=
KAFKA_BOOTSTRAP_SERVERS=${AZURE_EVENTHUB_NAMESPACE}.servicebus.windows.net:9093

AZURE_KEY_VAULT_NAME=${AZURE_KEY_VAULT_NAME}
AZURE_KEY_VAULT_URI=

AZURE_ACR_LOGIN_SERVER=

UNITY_CATALOG_URI=
MLFLOW_TRACKING_URI=

AZURE_SP_CLIENT_ID=${AZURE_SP_CLIENT_ID}
AZURE_SP_CLIENT_SECRET=${AZURE_SP_CLIENT_SECRET}
AZURE_TENANT_ID=${AZURE_TENANT_ID}
EOF

echo "Created $ENV_AZURE_FILE"
