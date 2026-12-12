"""Daily Iceberg table maintenance on DuckDB: `python catalog/maintain.py <record.json>`.

Every table of the `landing` and `mart` namespaces, one at a time:

  1. compact: iceberg_rewrite_data_files, data files to 128 MiB, a group of at least 5 files;
     the position deletes fully applied by the files it rewrites go in the same commit;
  2. expire: iceberg_expire_snapshots, snapshots older than EXPIRE_OLDER_THAN_DAYS (the
     current one kept). It deletes the files only the expired snapshots reached
     (clean_expired_files, on by default; best effort: a failed delete is logged by DuckDB,
     not raised).

Orphan files are not removed: duckdb-iceberg's iceberg_remove_orphan_files deletes only on
local paths and s3:// (duckdb/duckdb-iceberg#1842).

The iceberg extension is core_nightly's, duckdb-iceberg main built for the installed DuckDB:
the release's expire only drops snapshots from the metadata. Each table gets a fresh
connection with the token in ONELAKE_TOKEN_FILE, which the notebook rewrites every 5 minutes.
What each step did is read from the catalog (loadTable) before and after, never from what
DuckDB returns. Exits 1 only when every table attempted errored: maintenance never fails
the pipeline.
"""

from __future__ import annotations

import json
import os
import sys
import time
import urllib.request
from datetime import UTC, datetime, timedelta

import duckdb

ENDPOINT = os.environ["ONELAKE_ENDPOINT"]
WAREHOUSE = os.environ["WAREHOUSE_PATH"]
TOKEN_FILE = os.environ["ONELAKE_TOKEN_FILE"]
EXPIRE_DAYS = float(os.environ.get("EXPIRE_OLDER_THAN_DAYS") or 1)
BUDGET_MINUTES = float(os.environ.get("COMPACT_BUDGET_MINUTES") or 70)
NAMESPACES = ("landing", "mart")
TARGET_BYTES = 128 * 2**20
MIN_INPUT_FILES = 5
CATALOG = "iceberg_catalog"


def token() -> str:
    with open(TOKEN_FILE) as f:
        return f.read().strip()


def rest(path: str) -> dict:
    request = urllib.request.Request(
        f"{ENDPOINT}/v1/{WAREHOUSE}{path}", headers={"Authorization": f"Bearer {token()}"}
    )
    with urllib.request.urlopen(request, timeout=120) as r:
        return json.loads(r.read())


def tables() -> list[tuple[str, str]]:
    return [
        (ns, ident["name"])
        for ns in NAMESPACES
        for ident in rest(f"/namespaces/{ns}/tables")["identifiers"]
    ]


def state(ns: str, name: str) -> dict:
    """Snapshots in the history and the current snapshot's file counts, from the catalog."""
    md = rest(f"/namespaces/{ns}/tables/{name}")["metadata"]
    snaps = {s["snapshot-id"]: s for s in md.get("snapshots", [])}
    summary = snaps.get(md.get("current-snapshot-id"), {}).get("summary", {})
    return {
        "snapshots": len(snaps),
        "data_files": int(summary.get("total-data-files", 0)),
        "delete_files": int(summary.get("total-delete-files", 0)),
        "bytes": int(summary.get("total-files-size", 0)),
    }


def connect() -> duckdb.DuckDBPyConnection:
    """A fresh connection with the current token: the catalog attached as dbt's prod target
    attaches it (dbt/profiles.yml)."""
    t = token()
    con = duckdb.connect()
    con.execute("SET TimeZone = 'UTC'")
    con.execute("LOAD iceberg")
    con.execute(
        f"CREATE SECRET onelake_storage (TYPE azure, PROVIDER access_token, ACCESS_TOKEN '{t}')"
    )
    con.execute(
        f"ATTACH '{WAREHOUSE}' AS {CATALOG} (TYPE iceberg, ENDPOINT '{ENDPOINT}', TOKEN '{t}', "
        "ACCESS_DELEGATION_MODE 'none', STAGE_CREATE_TABLES 0, "
        "SKIP_CREATE_TABLE_METADATA_UPDATES 1, DEFAULT_SCHEMA 'dbo')"
    )
    return con


def oneline(exc: Exception) -> str:
    text = " ".join(f"{type(exc).__name__}: {exc}".split())
    return text if len(text) <= 600 else text[:600] + "..."


def maintain(ns: str, name: str) -> dict:
    entry: dict = {"table": f"{ns}.{name}"}
    error: dict[str, str] = {}
    entry["before"] = state(ns, name)
    con = connect()
    try:
        try:
            con.execute(
                f"CALL iceberg_rewrite_data_files('{CATALOG}.{ns}.{name}', "
                f"target_file_size_bytes => {TARGET_BYTES}, min_input_files => {MIN_INPUT_FILES})"
            )
        except Exception as exc:  # noqa: BLE001 - recorded, expire still runs
            error["compact"] = oneline(exc)
        entry["compacted"] = state(ns, name)
        cutoff = (datetime.now(UTC) - timedelta(days=EXPIRE_DAYS)).strftime("%Y-%m-%d %H:%M:%S")
        try:
            con.execute(
                f"CALL iceberg_expire_snapshots({CATALOG}.{ns}.{name}, "
                f"older_than => TIMESTAMP '{cutoff}', retain_last => 1)"
            )
        except Exception as exc:  # noqa: BLE001
            error["expire"] = oneline(exc)
    finally:
        con.close()
    entry["after"] = state(ns, name)
    if error:
        entry["error"] = error
    return entry


def main(record_path: str) -> int:
    duckdb.execute("FORCE INSTALL iceberg FROM core_nightly")
    duckdb.execute("LOAD iceberg")
    version = duckdb.execute(
        "SELECT extension_version FROM duckdb_extensions() WHERE extension_name = 'iceberg'"
    ).fetchall()[0][0]
    record = {
        "run_id": os.environ.get("RUN_ID", ""),
        "duckdb": duckdb.__version__,
        "iceberg_extension": f"core_nightly {version}",
        "settings": {
            "target_mb": TARGET_BYTES // 2**20,
            "min_input_files": MIN_INPUT_FILES,
            "expire_days": EXPIRE_DAYS,
        },
        "tables": [],
    }
    print(f"duckdb {duckdb.__version__}, iceberg extension core_nightly {version}", flush=True)

    def save() -> None:
        with open(record_path, "w") as f:
            json.dump(record, f, indent=2)

    todo = tables()
    print(f"{len(todo)} tables; budget {BUDGET_MINUTES:g} min", flush=True)
    start = time.monotonic()
    for i, (ns, name) in enumerate(todo, 1):
        if (time.monotonic() - start) / 60 >= BUDGET_MINUTES:
            record["tables"].append({"table": f"{ns}.{name}", "skipped": "budget spent"})
            continue
        t0 = time.monotonic()
        try:
            entry = maintain(ns, name)
        except Exception as exc:  # noqa: BLE001 - the next table still runs
            entry = {"table": f"{ns}.{name}", "error": {"load": oneline(exc)}}
        entry["seconds"] = round(time.monotonic() - t0, 1)
        record["tables"].append(entry)
        b, c, a = entry.get("before"), entry.get("compacted"), entry.get("after")
        line = f"[{i}/{len(todo)}] {ns}.{name} ({entry['seconds']} s)"
        if b and c and a:
            line += (
                f": data files {b['data_files']} -> {c['data_files']}, delete files "
                f"{b['delete_files']} -> {c['delete_files']}, snapshots {b['snapshots']} -> "
                f"{a['snapshots']}"
            )
        for step, message in entry.get("error", {}).items():
            line += f"\n  {step}: {message}"
        print(line, flush=True)
        save()
    record["finished"] = datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    save()
    attempted = [t for t in record["tables"] if "skipped" not in t]
    return 1 if attempted and all("error" in t for t in attempted) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "maintenance.json"))
