# Version inventory

Snapshot of the versions this repo deploys, recorded 2026-12-15 after the
refresh merge from the upstream base branch (`open-lakehouse/open-lakehouse@main`,
merge-base `4090bc3` → upstream tip `732e7215`, 132 upstream commits). Update
this file whenever a pin changes — the static gate
(`scripts/tools/verify-versions.sh`, wrapped by `tests/test_version_consistency.py`)
enforces agreement between `download-jars.sh`, `spark-defaults.conf.example`,
and `CLAUDE.md`; this doc is the human-facing record of the whole set, including
the Azure surface the gate does not cover.

## Core stack (local / docker-compose)

| Component | Version | Pinned in |
|-----------|---------|-----------|
| Spark | 4.1.0 (Scala 2.13, Java 21) | `apache/spark:4.1.0-scala2.13-java21-python3-r-ubuntu`, `docker-compose-spark41.yml` |
| Delta Lake | 4.3.1 | `delta-spark_2.13` / `delta-storage` jars, `scripts/tools/download-jars.sh` |
| Apache Iceberg | 1.10.0 | `iceberg-spark-runtime-4.0_2.13` jar |
| Unity Catalog OSS | 0.5.0 | `unitycatalog/unitycatalog:v0.5.0`, `docker-compose-unity-catalog.yml` |
| UC Spark connector family | spark 0.4.1 + client 0.5.1 + hadoop 0.5.1 | `scripts/tools/download-jars.sh` |
| MLflow | 3.14.0 | `ghcr.io/mlflow/mlflow:v3.14.0-full`, `docker/mlflow/Dockerfile` |
| Apache Airflow | 3.1.6 | `apache/airflow:3.1.6-python3.12`, `docker/airflow/Dockerfile` |
| Kafka / Zookeeper | Confluent 7.5.0 | `confluentinc/cp-kafka:7.5.0`, `docker-compose-kafka.yml` |
| SeaweedFS (S3) | 3.80 | `chrislusf/seaweedfs:3.80` |
| PostgreSQL (local) | 16 | `postgres:16` |
| Delta Sharing server | 1.3.10 | `lakehouse-delta-sharing:1.3.10` |
| UC web UI | `main-aadc6fc` (no versioned release exists) | `unitycatalog/unitycatalog-ui` |
| AWS SDK v2 bundle | 2.24.6 (exact, Hadoop 3.4.1 compat) | `bundle-2.24.6.jar` |
| Hadoop AWS / Azure | 3.4.1 | `hadoop-aws`, `hadoop-azure`, `hadoop-azure-datalake` jars |

## Azure runtime surface

Container Apps images built by `just azure-runtime-build` (see
`docker/azure/`); tags referenced by `terraform-azure/main.tf` locals:

| Image | Base | ACR tag |
|-------|------|---------|
| `unity-catalog-azure` | `unitycatalog/unitycatalog:v0.5.0` | `v0.5.0` |
| `mlflow-azure` | `ghcr.io/mlflow/mlflow:v3.14.0-full` | `3.14.0` |
| `spark-connect-azure` | `apache/spark:4.1.0-scala2.13-java21-python3-r-ubuntu` | `v0.1.0` |
| `airflow-azure` | `apache/airflow:3.1.6-python3.12` | `v0.1.0` |

Azure resource versions (`terraform-azure/`): PostgreSQL Flexible Server 16,
Terraform `>= 1.5.0`, providers `hashicorp/azurerm ~> 4.0`,
`hashicorp/random ~> 3.0`. The Spark classpath generated for the Azure profile
(`scripts/azure/generate-config.sh`) matches the pinned jar set above plus
`hadoop-azure`/`hadoop-azure-datalake` 3.4.1.

The AWS deployment (`terraform/`) pins provider `hashicorp/aws ~> 5.0` and
RDS PostgreSQL engine 16.

## Fleet standards alignment (underwright)

- **Build stamping.** `just azure-runtime-build` stamps every image with OCI
  labels — `org.opencontainers.image.revision` (git SHA),
  `org.opencontainers.image.created` (UTC build time), and
  `org.opencontainers.image.source` — so a deployed ACR image traces back to
  the exact commit that built it. Image tags default to `latest`; pass an
  explicit tag (as in `terraform-azure` locals) for reproducible deploys.
- **TDD evidence.** Unit suite (`pytest tests/ --ignore=tests/integration`,
  239 tests) runs in CI on every PR alongside the T0 version-consistency gate,
  Ruff, Black, ShellCheck, and terraform validate. Integration coverage is
  opt-in via registered pytest markers (`integration`, `merge`, `storage`,
  `network`, `dashboard`, `sharing`, ...).
- **Known gaps.** `jars.sha256` is not yet populated (the gate warns; run
  `download-jars.sh --lock` to fill it, then enable `--require-checksums` in
  CI). The Azure images have no automated CVE scan in this repo's CI.
