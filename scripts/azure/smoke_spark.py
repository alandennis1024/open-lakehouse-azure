"""Spark Connect helpers for scripts/azure/smoke.sh.

Each subcommand performs one smoke check against the deployed Spark Connect
server (LAKEHOUSE_SPARK_REMOTE) and exits 0 on success, 1 on failure. Output
goes to stdout/stderr for the shell wrapper to relay.

Subcommands:
    catalogs         Run SHOW CATALOGS and print the catalog list.
    adls-roundtrip   Write a small Parquet dataset to ADLS and read it back.

Environment:
    LAKEHOUSE_SPARK_REMOTE        sc://... connect URL (required)
    AZURE_STORAGE_ACCOUNT_NAME    ADLS account (adls-roundtrip)
    AZURE_STORAGE_CONTAINER_NAME  ADLS filesystem (adls-roundtrip)
    AZURE_SMOKE_ADLS_URI          full abfs:// or abfss:// URI override
                                  (default: abfs://<container>@<account>
                                   .dfs.core.windows.net/smoke-tests/roundtrip)
"""

from __future__ import annotations

import os
import sys
import time


def _fail(msg: str) -> int:
    print(f"smoke_spark: FAIL: {msg}", file=sys.stderr)
    return 1


def _connect_session():
    remote = os.environ.get("LAKEHOUSE_SPARK_REMOTE", "").strip()
    if not remote:
        raise RuntimeError("LAKEHOUSE_SPARK_REMOTE is not set")

    from pyspark.sql import SparkSession

    return SparkSession.builder.remote(remote).appName("azure-smoke").getOrCreate()


def _adls_uri() -> str:
    override = os.environ.get("AZURE_SMOKE_ADLS_URI", "").strip()
    if override:
        return override

    account = os.environ.get("AZURE_STORAGE_ACCOUNT_NAME", "").strip()
    container = os.environ.get("AZURE_STORAGE_CONTAINER_NAME", "warehouse").strip()
    if not account:
        raise RuntimeError("AZURE_STORAGE_ACCOUNT_NAME is not set")
    return f"abfs://{container}@{account}.dfs.core.windows.net/smoke-tests/roundtrip"


def cmd_catalogs() -> int:
    try:
        spark = _connect_session()
        rows = spark.sql("SHOW CATALOGS").collect()
        names = [r[0] for r in rows]
    except Exception as exc:  # noqa: BLE001 - report and fail, never crash
        return _fail(f"SHOW CATALOGS failed: {exc}")

    if not names:
        return _fail("SHOW CATALOGS returned no catalogs")

    print(f"catalogs: {', '.join(names)}")
    return 0


def cmd_adls_roundtrip() -> int:
    try:
        uri = _adls_uri()
    except RuntimeError as exc:
        return _fail(str(exc))

    try:
        from pyspark.sql import functions as f

        spark = _connect_session()
        marker = f"smoke-{int(time.time())}"
        df = spark.range(0, 5).withColumn("marker", f.lit(marker))
        df.write.mode("overwrite").parquet(uri)
        read_back = spark.read.parquet(uri).count()
    except Exception as exc:  # noqa: BLE001
        return _fail(f"ADLS round-trip via {uri} failed: {exc}")

    if read_back != 5:
        return _fail(f"ADLS round-trip read back {read_back} rows, expected 5")

    # Marker line consumed by smoke.sh for reporting/optional cleanup.
    print(f"wrote and read back 5 rows; marker={marker}")
    print(f"SMOKE_ADLS_PATH={uri}")
    return 0


COMMANDS = {
    "catalogs": cmd_catalogs,
    "adls-roundtrip": cmd_adls_roundtrip,
}


def main(argv: list[str]) -> int:
    if len(argv) != 1 or argv[0] not in COMMANDS:
        print(__doc__, file=sys.stderr)
        return 2
    return COMMANDS[argv[0]]()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
