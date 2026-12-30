"""Compare local Iceblood Iceberg tables with the DuckDB CI build on the same archive."""

import csv
from decimal import Decimal
from math import isclose
import os
from pathlib import Path
import subprocess

import duckdb
import iceblood
import pyarrow.parquet as pq


def compare_aggregates(name, expected, actual):
    # Different summation orders can straddle the last stored decimal place.
    # Regional farm totals add already-rounded units. Keep this tighter than the
    # 0.05 MWh rollup tolerance in assert_biz_curtailment_rules.
    tolerance = Decimal("0.001") if name == "mart.fct_curtailment_region" else Decimal("0.0001")
    rounded = []
    for left, right in zip(expected.order("ALL").fetchall(), actual.order("ALL").fetchall(), strict=True):
        for a, b in zip(left, right, strict=True):
            if a == b:
                continue
            if isinstance(a, float) and isinstance(b, float) and isclose(a, b, rel_tol=1e-12, abs_tol=1e-8):
                continue
            if isinstance(a, Decimal) and isinstance(b, Decimal) and abs(a - b) <= tolerance:
                rounded.append(abs(a - b))
                continue
            raise AssertionError(f"{name}: {left} vs {right}")
    if rounded:
        print(f"{name}: {len(rounded)} rounded values differ, maximum {max(rounded)}")


def run(target, command, *args):
    subprocess.run(["dbt", command, "--project-dir", "dbt", "--profiles-dir", "dbt",
                    "--target", target, *args], check=True)


def compare(database, folder):
    with duckdb.connect(str(database), read_only=True) as db, iceblood.connect(str(folder)) as lake:
        tables = db.sql("""
            SELECT table_schema || '.' || table_name FROM information_schema.tables
            WHERE table_schema IN ('mart', 'landing') ORDER BY 1
        """).fetchall()
        if not tables:
            raise RuntimeError("Missing DuckDB baseline")
        for (name,) in tables:
            cols = "model, csv_filename" if name == "landing.processed_files" else "*"
            sql = f"SELECT {cols} FROM {name}"
            actual = lake.sql(sql).arrow()
            db.register("actual", actual)
            expected = db.sql(sql)
            if expected.columns != actual.column_names or expected.types != db.table("actual").types:
                raise AssertionError(f"{name}: {expected.columns} {expected.types} vs {actual.schema}")
            if name.startswith("mart.fct_curtailment") or name.endswith(("_daily", "_hourly")):
                compare_aggregates(name, expected, db.table("actual"))
                continue
            diff = db.sql(f"""
                ({sql} EXCEPT ALL FROM actual) UNION ALL
                (FROM actual EXCEPT ALL {sql}) LIMIT 2
            """).fetchall()
            if diff:
                raise AssertionError(f"{name}: differing rows {diff}")
            print(name, actual.num_rows, flush=True)
        return db.execute("SELECT count(*) FROM landing.processed_files").fetchone()[0]


def main():
    root = Path(os.environ["RUNNER_TEMP"]).resolve(strict=True)
    archive = root / "archive"
    folder = root / "iceblood"
    database = root / "baseline.duckdb"
    folder.mkdir()
    if database.exists() or archive.is_symlink():
        raise RuntimeError("Expected a fresh runner-local archive and database")
    os.environ.update(FILES_PATH=str(archive), ICEBLOOD_CI_FOLDER=str(folder),
                      DBT_DUCKDB_PATH=str(database), TZ="UTC")
    log = archive / "csv_archive_log.parquet"
    full = pq.read_table(log)
    daily = [i for i, kind in enumerate(full["source_type"].to_pylist()) if kind == "daily"]
    if len(daily) < 2:
        raise RuntimeError("Two daily files required for the incremental check")
    pq.write_table(full.filter([i != daily[0] for i in range(len(full))]), log)
    for stage in ("initial", "replay", "increment"):
        print(f"::group::{stage}", flush=True)
        if stage == "increment":
            pq.write_table(full, log)
            registration = archive / "csv" / "duid" / "registration.csv"
            with registration.open(encoding="utf-8-sig", newline="") as stream:
                header, *rows = csv.reader(stream)
            participant = header.index("Participant")
            for row in rows:
                if row[participant]:
                    row[participant] += " CI"
            with registration.open("w", encoding="utf-8", newline="") as stream:
                csv.writer(stream).writerows([header, *rows])
        for target in ("iceblood_ci", "ci"):
            run(target, "run", "--exclude", "tag:powerbi")
            run(target, "run", "--select", "tag:powerbi")
        count = compare(database, folder)
        if stage == "initial":
            initial = count
        elif stage == "replay" and count != initial:
            raise AssertionError("Replay changed the watermark")
        elif stage == "increment" and count <= initial:
            raise AssertionError("New files were not recorded")
        print("::endgroup::", flush=True)
    for target in ("iceblood_ci", "ci"):
        run(target, "test")


if __name__ == "__main__":
    main()
