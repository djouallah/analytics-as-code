"""Run dbt on Polars (`--target polars`) against the OneLake Iceberg REST catalog.

Exports `AZURE_STORAGE_TOKEN = ONELAKE_TOKEN` (used by Polars SQL's `read_csv()` and
`read_parquet()` on `abfss://`), invokes dbt in-process via `dbtRunner`, and records any
landing-fact batches that succeeded into `landing.processed_files` via PyIceberg so the
watermark stays 100% synchronized with DuckDB, Sail, and Velox.

Usage:
    python dbt/runners/run_polars.py run --exclude tag:powerbi
    python dbt/runners/run_polars.py run --select tag:powerbi

Environment contract (same as DuckDB/Sail/Velox targets):
    ONELAKE_TOKEN      storage bearer token (https://storage.azure.com/)
    WAREHOUSE_PATH     {workspace_id}/{lakehouse_id}
    ONELAKE_ENDPOINT   https://onelake.table.fabric.microsoft.com/iceberg (default)
    FILES_PATH         abfss://{ws}@onelake.dfs.fabric.microsoft.com/{lh}/Files
    process_limit      files turned into fact rows per feed per run (optional)
"""

from __future__ import annotations

import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path

PUBLIC_ONELAKE_ENDPOINT = "https://onelake.table.fabric.microsoft.com/iceberg"
REPO = Path(__file__).resolve().parents[2]


def append_processed_files(batches: dict[str, list[str]]) -> None:
    """Append `(model, csv_filename, processed_at)` rows into `landing.processed_files`."""
    rows_model: list[str] = []
    rows_file: list[str] = []
    now = datetime.now(timezone.utc)
    for model_name, filenames in batches.items():
        for fn in filenames:
            rows_model.append(model_name)
            rows_file.append(fn)
    if not rows_model:
        return

    import pyarrow as pa
    from pyiceberg.catalog.rest import RestCatalog

    token = os.environ["ONELAKE_TOKEN"].strip()
    endpoint = os.environ.get("ONELAKE_ENDPOINT", PUBLIC_ONELAKE_ENDPOINT).strip().rstrip("/")
    warehouse = os.environ["WAREHOUSE_PATH"].strip()

    catalog = RestCatalog(
        name="iceberg_catalog",
        uri=endpoint,
        warehouse=warehouse,
        token=token,
        **{
            "adls.account-name": "onelake",
            "adls.account-host": "onelake.blob.fabric.microsoft.com",
            "adls.token": token,
        },
    )
    tbl = catalog.load_table("landing.processed_files")
    schema = pa.schema([
        pa.field("model", pa.string()),
        pa.field("csv_filename", pa.string()),
        pa.field("processed_at", pa.timestamp("us", tz="UTC")),
    ])
    batch = pa.table(
        {
            "model": rows_model,
            "csv_filename": rows_file,
            "processed_at": [now] * len(rows_model),
        },
        schema=schema,
    )
    tbl.append(batch)
    print(f"recorded {len(rows_model)} processed file(s) in landing.processed_files")


def main(argv: list[str]) -> int:
    if not argv:
        raise SystemExit("usage: python dbt/runners/run_polars.py <dbt args...>")

    token = os.environ.get("ONELAKE_TOKEN", "").strip()
    if not token:
        raise SystemExit("ONELAKE_TOKEN is not set")
    if not os.environ.get("WAREHOUSE_PATH", "").strip():
        raise SystemExit("WAREHOUSE_PATH is not set")

    # Polars SQL read_csv()/read_parquet() on abfss:// authenticate via AZURE_STORAGE_TOKEN.
    os.environ["AZURE_STORAGE_TOKEN"] = token

    from dbt.cli.main import dbtRunner

    pending_batches: dict[str, list[str]] = {}
    succeeded_models: set[str] = set()

    def on_event(event) -> None:
        name = event.info.name
        if name.startswith("JinjaLog"):
            msg = (event.info.msg or "").lstrip()
            if msg.startswith('{"polars_batch":'):
                try:
                    payload = json.loads(msg)["polars_batch"]
                    pending_batches[payload["model"]] = list(payload["files"])
                except Exception:
                    pass
        elif name == "NodeFinished":
            node = event.data.node_info
            if node.resource_type == "model" and node.node_status == "success":
                succeeded_models.add(node.node_name)

    os.chdir(REPO)
    args = [*argv]
    if "--target" not in args and "-t" not in args:
        args += ["--target", "polars"]
    if "--project-dir" not in args:
        args += ["--project-dir", "dbt"]
    if "--profiles-dir" not in args:
        args += ["--profiles-dir", "dbt"]

    res = dbtRunner(callbacks=[on_event]).invoke(args)
    if res.exception is not None:
        print(res.exception, file=sys.stderr)

    # Record processed_files for every landing fact whose merge succeeded (even if a later
    # model failed, matching DuckDB/Spark's per-model post_hook semantics).
    completed = {m: files for m, files in pending_batches.items() if m in succeeded_models}
    if completed:
        append_processed_files(completed)

    return 0 if res.success else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
