"""Run dbt on LakeSail (`--target sail`) against the OneLake Iceberg REST catalog.

Starts Sail's in-process Spark Connect server (no JVM) configured with the same OneLake
Iceberg catalog (`WAREHOUSE_PATH` / `ONELAKE_ENDPOINT` / `ONELAKE_TOKEN`) as the DuckDB
targets, sets `spark.sql.session.timeZone = UTC` (matching DuckDB's `TimeZone: UTC`),
exports `SPARK_REMOTE` for dbt-spark's `method: session`, and invokes dbt in-process.

Usage:
    python scripts/run_sail.py run --exclude stg_csv_archive_log tag:powerbi
    python scripts/run_sail.py run --select tag:powerbi
    python scripts/run_sail.py parse

Environment contract (same as dbt's prod/dev DuckDB targets):
    ONELAKE_TOKEN      storage bearer token (https://storage.azure.com/)
    WAREHOUSE_PATH     {workspace_id}/{lakehouse_id}
    ONELAKE_ENDPOINT   https://onelake.table.fabric.microsoft.com/iceberg (default)
    FILES_PATH         abfss://{ws}@onelake.dfs.fabric.microsoft.com/{lh}/Files
    process_limit      files turned into fact rows per feed per run (optional)
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

PUBLIC_ONELAKE_ENDPOINT = "https://onelake.table.fabric.microsoft.com/iceberg"
CATALOG_CACHE_SECONDS = 3600
REPO = Path(__file__).resolve().parent.parent


def configure_sail_env() -> None:
    token = os.environ.get("ONELAKE_TOKEN", "").strip()
    warehouse = os.environ.get("WAREHOUSE_PATH", "").strip()
    endpoint = os.environ.get("ONELAKE_ENDPOINT", PUBLIC_ONELAKE_ENDPOINT).strip().rstrip("/")
    if not token:
        raise SystemExit("ONELAKE_TOKEN is not set")
    if not warehouse:
        raise SystemExit("WAREHOUSE_PATH is not set")

    # Sail reads its configuration from the environment once when SparkConnectServer starts.
    # AZURE_STORAGE_TOKEN signs OneLake Files/ and Tables/ storage requests directly (takes
    # precedence over AZURE_CLIENT_ID / AZURE_TENANT_ID exported by azure/login).
    os.environ["AZURE_STORAGE_TOKEN"] = token
    os.environ.setdefault("SAIL_OPTIMIZER__ENABLE_JOIN_REORDER", "true")
    os.environ.setdefault("SAIL_EXECUTION__COLLECT_STATISTICS", "true")

    if endpoint == PUBLIC_ONELAKE_ENDPOINT:
        where = f'type="onelake", url="{warehouse}", api="iceberg", bearer_token="{token}"'
    else:
        where = (
            f'type="iceberg-rest", uri="{endpoint}", '
            f'warehouse="{warehouse}", bearer_access_token="{token}"'
        )
    cache = (
        f'table_cache_type="session", table_cache_ttl_secs={CATALOG_CACHE_SECONDS}, '
        f'database_cache_type="session", database_cache_ttl_secs={CATALOG_CACHE_SECONDS}'
    )
    os.environ["SAIL_CATALOG__LIST"] = f'[{{{where}, name="iceberg_catalog", {cache}}}]'
    os.environ["SAIL_CATALOG__DEFAULT_CATALOG"] = "iceberg_catalog"


def main(argv: list[str]) -> int:
    if not argv:
        raise SystemExit("usage: python scripts/run_sail.py <dbt args...>")

    configure_sail_env()

    from dbt.cli.main import dbtRunner
    from pysail.spark import SparkConnectServer
    from pyspark.sql import SparkSession

    server = SparkConnectServer()
    server.start()
    spark = None
    try:
        _, port = server.listening_address
        remote = f"sc://localhost:{port}"
        os.environ["SPARK_REMOTE"] = remote
        spark = SparkSession.builder.remote(remote).getOrCreate()
        # Match DuckDB's TimeZone: UTC — AEMO wall-clock strings are stored as TIMESTAMPTZ
        # labelled UTC so both engines write identical Iceberg timestamptz instants.
        spark.conf.set("spark.sql.session.timeZone", "UTC")
        # Ensure landing and mart namespaces exist before dbt touches them.
        spark.sql("CREATE NAMESPACE IF NOT EXISTS landing")
        spark.sql("CREATE NAMESPACE IF NOT EXISTS mart")

        os.chdir(REPO)
        args = [*argv]
        if "--target" not in args and "-t" not in args:
            args += ["--target", "sail"]
        if "--project-dir" not in args:
            args += ["--project-dir", "dbt"]
        if "--profiles-dir" not in args:
            args += ["--profiles-dir", "dbt"]

        res = dbtRunner().invoke(args)
        if res.exception is not None:
            print(res.exception, file=sys.stderr)
        return 0 if res.success else 1
    finally:
        for handle in (spark, server):
            if handle is not None:
                try:
                    handle.stop()
                except Exception as exc:
                    print(f"warning: stop failed: {exc}", file=sys.stderr)


if __name__ == "__main__":
    rc = main(sys.argv[1:])
    # Sail's gRPC server runs on non-daemon threads; returning normally hangs the process.
    sys.stdout.flush()
    sys.stderr.flush()
    os._exit(rc)
