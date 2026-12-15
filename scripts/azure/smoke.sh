#!/usr/bin/env bash
# Azure post-deploy smoke validator.
#
# Verifies the stack deployed by `just azure-apply` is reachable and working.
# Each check prints an explicit [PASS] or [FAIL] line; the script exits
# non-zero if any check fails and always runs every requested check (a dead
# endpoint reports FAIL — it does not abort the run).
#
# Checks:
#   uc-rest          GET /api/2.1/unity-catalog/catalogs -> 200, 'unity' present
#   spark-connect    SHOW CATALOGS over LAKEHOUSE_SPARK_REMOTE (Spark Connect)
#   mlflow           GET /api/2.0/mlflow/experiments/search -> 200
#   airflow          GET /api/v2/monitor/health -> 200 + 'healthy'
#   adls-roundtrip   write + read back a Parquet dataset on ADLS via Spark
#
# Usage:
#   scripts/azure/smoke.sh              # run all checks
#   scripts/azure/smoke.sh uc-rest      # run only the named check(s)
#   scripts/azure/smoke.sh --list       # list check names
#
# Configuration is read from .env then .env.azure (same order as the lakehouse
# CLI). Environment overrides:
#   AZURE_SMOKE_ROOT            repo root containing .env/.env.azure (testing)
#   AZURE_SMOKE_PYTHON          python executable used for the Spark helper
#                               (default: poetry env if present, else python3)
#   AZURE_SMOKE_SPARK_TIMEOUT   seconds allowed per Spark check (default 120)
#   AZURE_SMOKE_HTTP_TIMEOUT    curl --max-time per HTTP check (default 20)
#   AZURE_SMOKE_ADLS_URI        full abfs:// or abfss:// URI for the round-trip

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${AZURE_SMOKE_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"

RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
NC='\033[0m'
if [ ! -t 1 ] || [ -n "${NO_COLOR:-}" ]; then
    RED='' GREEN='' BLUE='' NC=''
fi

ALL_CHECKS=(uc-rest spark-connect mlflow airflow adls-roundtrip)

SMOKE_HTTP_TIMEOUT="${AZURE_SMOKE_HTTP_TIMEOUT:-20}"
SMOKE_SPARK_TIMEOUT="${AZURE_SMOKE_SPARK_TIMEOUT:-120}"

# ---------------------------------------------------------------------------
# Environment
# ---------------------------------------------------------------------------

# Same precedence as the lakehouse CLI: .env first, then the .env.azure overlay.
for env_file in "${ROOT_DIR}/.env" "${ROOT_DIR}/.env.azure"; do
    if [ -f "${env_file}" ]; then
        set -a
        # shellcheck source=/dev/null
        source "${env_file}"
        set +a
    fi
done

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

detail() {
    echo "    $1"
}

report() {
    local status="$1" name="$2" msg="${3:-}"
    if [ "${status}" = "PASS" ]; then
        echo -e "${GREEN}[PASS]${NC} ${name}  ${msg}"
    else
        echo -e "${RED}[FAIL]${NC} ${name}  ${msg}"
    fi
}

# Single reusable response-body file. It must be created in the parent shell:
# http_get runs inside $(...) so assignments made there would be lost.
BODY_FILE="$(mktemp)"

cleanup() {
    rm -f "${BODY_FILE}"
}
trap cleanup EXIT

http_get() {
    # GET $1, write body to $BODY_FILE, print the HTTP status code ("000" when
    # the request could not be completed). Extra curl flags may follow the URL.
    local url="$1"
    shift
    local code
    code="$(curl -sS \
        -o "${BODY_FILE}" \
        -w '%{http_code}' \
        --connect-timeout 5 \
        --max-time "${SMOKE_HTTP_TIMEOUT}" \
        "$@" "${url}" 2>/dev/null)"
    echo "${code:-000}"
}

# Run the Python Spark Connect helper. AZURE_SMOKE_PYTHON overrides the
# interpreter (used by tests); otherwise prefer the poetry env when it exists.
run_spark_helper() {
    local subcommand="$1"
    local script="${SCRIPT_DIR}/smoke_spark.py"
    local -a cmd

    if [ -n "${AZURE_SMOKE_PYTHON:-}" ]; then
        cmd=("${AZURE_SMOKE_PYTHON}" "${script}" "${subcommand}")
    elif command -v poetry >/dev/null 2>&1 \
        && poetry -C "${ROOT_DIR}" env info --path >/dev/null 2>&1; then
        cmd=(poetry -C "${ROOT_DIR}" run python "${script}" "${subcommand}")
    else
        cmd=(python3 "${script}" "${subcommand}")
    fi

    if command -v timeout >/dev/null 2>&1; then
        cmd=(timeout "${SMOKE_SPARK_TIMEOUT}" "${cmd[@]}")
    fi

    "${cmd[@]}"
}

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------

check_uc_rest() {
    local base="${UNITY_CATALOG_URI:-}"
    if [ -z "${base}" ]; then
        detail "UNITY_CATALOG_URI is not set"
        return 1
    fi
    local url="${base%/}/api/2.1/unity-catalog/catalogs"
    local code
    code="$(http_get "${url}")"
    if [ "${code}" != "200" ]; then
        detail "GET ${url} -> HTTP ${code}"
        return 1
    fi
    if ! grep -Eq '"name"[[:space:]]*:[[:space:]]*"unity"' "${BODY_FILE}"; then
        detail "GET ${url} -> 200 but 'unity' catalog not present in response"
        return 1
    fi
    detail "GET ${url} -> 200, 'unity' catalog present"
    return 0
}

check_spark_connect() {
    if [ -z "${LAKEHOUSE_SPARK_REMOTE:-}" ]; then
        detail "LAKEHOUSE_SPARK_REMOTE is not set"
        return 1
    fi
    local out
    if out="$(run_spark_helper catalogs 2>&1)"; then
        detail "SHOW CATALOGS via ${LAKEHOUSE_SPARK_REMOTE}: ${out}"
        return 0
    fi
    detail "SHOW CATALOGS via ${LAKEHOUSE_SPARK_REMOTE} failed: ${out}"
    return 1
}

check_mlflow() {
    local base="${MLFLOW_TRACKING_URI:-}"
    if [ -z "${base}" ]; then
        detail "MLFLOW_TRACKING_URI is not set"
        return 1
    fi
    local url="${base%/}/api/2.0/mlflow/experiments/search?max_results=1"
    local code
    code="$(http_get "${url}")"
    if [ "${code}" != "200" ]; then
        detail "GET ${url} -> HTTP ${code}"
        return 1
    fi
    detail "GET ${url} -> 200"
    return 0
}

check_airflow() {
    local base="${AIRFLOW_UI_URL:-}"
    if [ -z "${base}" ]; then
        detail "AIRFLOW_UI_URL is not set"
        return 1
    fi
    local url="${base%/}/api/v2/monitor/health"
    local -a auth=()
    if [ -n "${AIRFLOW_ADMIN_USER:-}" ] && [ -n "${AIRFLOW_ADMIN_PASSWORD:-}" ]; then
        auth=(-u "${AIRFLOW_ADMIN_USER}:${AIRFLOW_ADMIN_PASSWORD}")
    fi
    local code
    code="$(http_get "${url}" "${auth[@]}")"
    if [ "${code}" != "200" ]; then
        detail "GET ${url} -> HTTP ${code}"
        return 1
    fi
    if ! grep -qi 'healthy' "${BODY_FILE}"; then
        detail "GET ${url} -> 200 but no 'healthy' status in response"
        return 1
    fi
    detail "GET ${url} -> 200, healthy"
    return 0
}

check_adls_roundtrip() {
    local missing=()
    [ -n "${LAKEHOUSE_SPARK_REMOTE:-}" ] || missing+=("LAKEHOUSE_SPARK_REMOTE")
    if [ -z "${AZURE_SMOKE_ADLS_URI:-}" ] && [ -z "${AZURE_STORAGE_ACCOUNT_NAME:-}" ]; then
        missing+=("AZURE_STORAGE_ACCOUNT_NAME (or AZURE_SMOKE_ADLS_URI)")
    fi
    if [ ${#missing[@]} -gt 0 ]; then
        detail "missing env: ${missing[*]}"
        return 1
    fi
    local out
    if out="$(run_spark_helper adls-roundtrip 2>&1)"; then
        while IFS= read -r line; do detail "${line}"; done <<<"${out}"
        detail "ADLS write+read round-trip verified"
        return 0
    fi
    detail "ADLS round-trip failed: ${out}"
    return 1
}

# ---------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------

usage() {
    cat <<'EOF'
Usage: smoke.sh [--list] [--help] [check ...]

Runs post-deploy smoke checks against the Azure stack. With no arguments all
checks run; pass check names to run a subset. Exits non-zero on any failure.

Checks:
  uc-rest          GET /api/2.1/unity-catalog/catalogs -> 200, 'unity' present
  spark-connect    SHOW CATALOGS over LAKEHOUSE_SPARK_REMOTE (Spark Connect)
  mlflow           GET /api/2.0/mlflow/experiments/search -> 200
  airflow          GET /api/v2/monitor/health -> 200 + 'healthy'
  adls-roundtrip   write + read back a Parquet dataset on ADLS via Spark

Options:
  --list   list check names
  --help   show this help

Environment (see header comments for the full list):
  AZURE_SMOKE_PYTHON   interpreter override for the Spark helper
  AZURE_SMOKE_ROOT     repo root used to locate .env / .env.azure
EOF
}

is_known_check() {
    local c
    for c in "${ALL_CHECKS[@]}"; do
        [ "$1" = "${c}" ] && return 0
    done
    return 1
}

main() {
    local requested=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --list)
                printf '%s\n' "${ALL_CHECKS[@]}"
                exit 0
                ;;
            -*)
                echo "Unknown option: $1" >&2
                exit 2
                ;;
            *)
                if ! is_known_check "$1"; then
                    echo "Unknown check: $1" >&2
                    echo "Valid checks: ${ALL_CHECKS[*]}" >&2
                    exit 2
                fi
                requested+=("$1")
                ;;
        esac
        shift
    done
    [ ${#requested[@]} -eq 0 ] && requested=("${ALL_CHECKS[@]}")

    echo -e "${BLUE}Azure post-deploy smoke tests${NC}"
    if [ -n "${LAKEHOUSE_SPARK_REMOTE:-}" ]; then
        echo -e "${BLUE}Spark Connect: ${LAKEHOUSE_SPARK_REMOTE}${NC}"
    fi
    echo ""

    local failures=0
    local check func out rc
    for check in "${requested[@]}"; do
        func="check_${check//-/_}"
        out="$(${func} 2>&1)"
        rc=$?
        if [ ${rc} -eq 0 ]; then
            report PASS "${check}" "$(echo "${out}" | tail -1 | sed 's/^    //')"
        else
            report FAIL "${check}" "$(echo "${out}" | tail -1 | sed 's/^    //')"
        fi
        # Show any extra detail lines beneath the status line.
        echo "${out}" | sed '$d' | sed 's/^/    /'
        [ ${rc} -eq 0 ] || failures=$((failures + 1))
    done

    echo ""
    if [ ${failures} -eq 0 ]; then
        echo -e "${GREEN}All ${#requested[@]} check(s) passed${NC}"
        return 0
    fi
    echo -e "${RED}${failures} of ${#requested[@]} check(s) failed${NC}"
    return 1
}

main "$@"
