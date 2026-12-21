"""Check Parquet layout of OneLake Iceberg tables against Power BI Direct Lake rules.

    python catalog/check_parquet_layout.py [mart.fct_summary ...] [--json layout.json] [--strict]

Grounded in djouallah/direct-lake-parquet-layout (~1.1B real rows on live Fabric capacity):
  1. Row groups: target 2M-6M rows per group for large tables (>= 1M rows) — never tiny library
     defaults (e.g. DuckDB's 122,880 rows made cold Direct Lake queries 3.5x slower). Too few
     row groups on very large tables (< 8 groups for >= 50M rows) starve warm multi-thread scans.
  2. Dictionary encoding: keep dictionary encoding active across column chunks (measured via
     `dictionary_page_offset` & `encodings` from DuckDB's `parquet_metadata()`).
  3. V-Order marker: checks `com.microsoft.parquet.vorder.enabled` in `parquet_kv_metadata()`.

Reads live data file paths from `iceberg_metadata()` (OneLake Iceberg REST catalog), then runs
a single DuckDB `parquet_metadata()` + `parquet_kv_metadata()` pass over each table's live files
so footers are read once. Writes Markdown to stdout (and `$GITHUB_STEP_SUMMARY` when set).

Env contract (same as dbt/profiles.yml):
    ONELAKE_ENDPOINT, WAREHOUSE_PATH, ONELAKE_TOKEN, AZURE_TRANSPORT_OPTION_TYPE (optional)
    ICEBERG_EXTENSION_REPOSITORY (optional, core_nightly in Table Maintenance)
"""

from __future__ import annotations

import argparse
import json
import os
import statistics
import sys
from datetime import datetime, timezone

import duckdb

# Default tables checked when none are passed on the command line (the Direct Lake mart facts
# and key dimensions; `mart.fct_summary` gets per-column encoding breakdown by default).
DEFAULT_TABLES = [
    "mart.fct_summary",
    "mart.fct_region",
    "mart.fct_interconnector",
    "mart.fct_summary_daily",
    "mart.fct_region_daily",
    "mart.fct_curtailment",
    "mart.fct_curtailment_region",
    "mart.dim_duid",
]

# Layout rule thresholds from djouallah/direct-lake-parquet-layout.
LARGE_TABLE_ROWS = 1_000_000
HUGE_TABLE_ROWS = 50_000_000
MIN_HEALTHY_RG_ROWS = 500_000       # flag tiny row groups (e.g. 122k library default)
IDEAL_RG_MIN = 2_000_000            # 2M-6M target band for large Direct Lake facts
IDEAL_RG_MAX = 6_000_000
MIN_HUGE_TABLE_RGS = 8              # avoid starving warm multi-threaded Direct Lake scans


def connect_iceberg() -> duckdb.DuckDBPyConnection:
    con = duckdb.connect(":memory:")
    con.install_extension("iceberg", repository=os.environ.get("ICEBERG_EXTENSION_REPOSITORY"))
    con.load_extension("iceberg")
    transport = os.environ.get("AZURE_TRANSPORT_OPTION_TYPE", "default")
    con.execute(f"SET GLOBAL azure_transport_option_type = '{transport}'")
    con.execute(
        f"CREATE SECRET onelake_storage (TYPE azure, PROVIDER access_token, "
        f"ACCESS_TOKEN '{os.environ['ONELAKE_TOKEN']}')"
    )
    con.execute(
        f"ATTACH '{os.environ['WAREHOUSE_PATH']}' AS iceberg_catalog "
        f"(TYPE iceberg, ENDPOINT '{os.environ['ONELAKE_ENDPOINT']}', "
        f"TOKEN '{os.environ['ONELAKE_TOKEN']}', ACCESS_DELEGATION_MODE 'none')"
    )
    return con


def live_data_files(con: duckdb.DuckDBPyConnection, table: str) -> list[str]:
    """Return live Iceberg DATA file paths for `schema.table` via iceberg_metadata()."""
    rows = con.execute(
        f"SELECT DISTINCT file_path FROM iceberg_metadata(iceberg_catalog.{table}) "
        f"WHERE status <> 'DELETED' AND content = 'DATA' ORDER BY file_path"
    ).fetchall()
    return [r[0] for r in rows if r[0]]


def inspect_parquet_files(
    con: duckdb.DuckDBPyConnection,
    files: list[str],
    include_columns: bool = False,
) -> dict:
    """Inspect a list of Parquet files with DuckDB parquet_metadata() & parquet_kv_metadata().

    Pure w.r.t. catalog: works on local paths in unit tests and `abfss://` paths on OneLake.
    """
    if not files:
        return {
            "num_files": 0,
            "num_row_groups": 0,
            "total_rows": 0,
            "min_rg_rows": 0,
            "avg_rg_rows": 0,
            "median_rg_rows": 0,
            "max_rg_rows": 0,
            "size_mb": 0.0,
            "compression": [],
            "vorder_files": 0,
            "dict_coverage_pct": 0.0,
            "warnings": ["no live data files"],
            "columns": {},
        }

    # Row-group & column-chunk metadata in one pass.
    rg_rows = con.execute(
        """
        SELECT
            file_name,
            row_group_id,
            MAX(row_group_num_rows) AS rg_rows,
            SUM(total_compressed_size) AS comp_bytes
        FROM parquet_metadata($1)
        GROUP BY file_name, row_group_id
        """,
        [files],
    ).fetchall()

    col_rows = con.execute(
        """
        SELECT
            path_in_schema,
            type,
            encodings,
            dictionary_page_offset,
            compression,
            total_compressed_size
        FROM parquet_metadata($1)
        """,
        [files],
    ).fetchall()

    vorder_rows = con.execute(
        """
        SELECT COUNT(DISTINCT file_name)
        FROM parquet_kv_metadata($1)
        WHERE lower(CAST(key AS VARCHAR)) = 'com.microsoft.parquet.vorder.enabled'
          AND lower(CAST(value AS VARCHAR)) = 'true'
        """,
        [files],
    ).fetchone()
    vorder_files = int(vorder_rows[0] or 0) if vorder_rows else 0

    rg_counts = [int(r[2] or 0) for r in rg_rows]
    total_rows = sum(rg_counts)
    total_bytes = sum(int(r[3] or 0) for r in rg_rows)

    compressions: set[str] = set()
    cols: dict[str, dict] = {}
    total_chunks = 0
    dict_chunks = 0
    for path, col_type, encodings, dict_offset, comp, comp_size in col_rows:
        if comp:
            compressions.add(str(comp))
        has_dict = bool(dict_offset) or ("DICTIONARY" in str(encodings or "").upper())
        total_chunks += 1
        if has_dict:
            dict_chunks += 1
        c = cols.setdefault(
            str(path),
            {"type": str(col_type), "encodings": set(), "dict_chunks": 0, "chunks": 0, "mb": 0.0},
        )
        for enc in str(encodings or "").split(","):
            if enc.strip():
                c["encodings"].add(enc.strip())
        if has_dict:
            c["dict_chunks"] += 1
        c["chunks"] += 1
        c["mb"] += (comp_size or 0) / 1_048_576

    avg_rg = int(round(total_rows / len(rg_counts))) if rg_counts else 0
    med_rg = int(round(statistics.median(rg_counts))) if rg_counts else 0
    dict_pct = round(100.0 * dict_chunks / total_chunks, 1) if total_chunks else 0.0

    warnings: list[str] = []
    if total_rows >= LARGE_TABLE_ROWS:
        if med_rg < MIN_HEALTHY_RG_ROWS:
            warnings.append(
                f"tiny row groups (median {med_rg:,} < {MIN_HEALTHY_RG_ROWS:,}; "
                f"target {IDEAL_RG_MIN // 1_000_000}M-{IDEAL_RG_MAX // 1_000_000}M)"
            )
        elif med_rg < IDEAL_RG_MIN:
            warnings.append(
                f"below 2M-6M ideal Direct Lake row-group band (median {med_rg:,})"
            )
    if total_rows >= HUGE_TABLE_ROWS and len(rg_counts) < MIN_HUGE_TABLE_RGS:
        warnings.append(
            f"few row groups ({len(rg_counts)} < {MIN_HUGE_TABLE_RGS}) — may starve warm scans"
        )
    if total_rows >= LARGE_TABLE_ROWS and dict_pct < 80.0:
        warnings.append(f"low dictionary encoding coverage ({dict_pct:.1f}%)")

    col_summary = {}
    if include_columns:
        col_summary = {
            name: {
                "type": c["type"],
                "encodings": sorted(c["encodings"]),
                "dict_chunks": c["dict_chunks"],
                "chunks": c["chunks"],
                "mb": round(c["mb"], 2),
            }
            for name, c in sorted(cols.items())
        }

    return {
        "num_files": len(files),
        "num_row_groups": len(rg_counts),
        "total_rows": total_rows,
        "min_rg_rows": min(rg_counts) if rg_counts else 0,
        "avg_rg_rows": avg_rg,
        "median_rg_rows": med_rg,
        "max_rg_rows": max(rg_counts) if rg_counts else 0,
        "size_mb": round(total_bytes / 1_048_576, 2),
        "compression": sorted(compressions),
        "vorder_files": vorder_files,
        "dict_coverage_pct": dict_pct,
        "warnings": warnings,
        "columns": col_summary,
    }


def format_markdown(results: dict[str, dict]) -> str:
    lines = [
        "### Direct Lake Parquet Layout Report",
        "",
        "| table | rows | files | row groups | median RG rows | size MB | dict % | vorder | status |",
        "|---|--:|--:|--:|--:|--:|--:|--:|---|",
    ]
    for table, s in results.items():
        if "error" in s:
            lines.append(f"| `{table}` | — | — | — | — | — | — | — | error: {s['error']} |")
            continue
        vorder = f"{s['vorder_files']}/{s['num_files']}"
        status = "OK" if not s["warnings"] else "; ".join(s["warnings"])
        lines.append(
            f"| `{table}` | {s['total_rows']:,} | {s['num_files']:,} | {s['num_row_groups']:,} "
            f"| {s['median_rg_rows']:,} | {s['size_mb']:,.2f} | {s['dict_coverage_pct']:.1f}% "
            f"| {vorder} | {status} |"
        )

    for table, s in results.items():
        cols = s.get("columns") or {}
        if not cols:
            continue
        lines += [
            "",
            f"#### Column encodings — `{table}`",
            "",
            "| column | type | encodings | dict chunks | size MB |",
            "|---|---|---|--:|--:|",
        ]
        for col, c in cols.items():
            encs = ", ".join(c["encodings"]) or "—"
            lines.append(
                f"| `{col}` | `{c['type']}` | `{encs}` | {c['dict_chunks']}/{c['chunks']} | {c['mb']:,.2f} |"
            )
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Inspect Direct Lake Parquet layout of Iceberg tables.")
    parser.add_argument("tables", nargs="*", help="Schema-qualified tables (default: core mart tables)")
    parser.add_argument("--columns-for", default="mart.fct_summary",
                        help="Comma-separated tables for per-column encoding breakdown (default: mart.fct_summary)")
    parser.add_argument("--json", dest="json_out", help="Write structured JSON report to this path")
    parser.add_argument("--strict", action="store_true", help="Exit 1 if any table reports layout warnings")
    args = parser.parse_args(argv)

    env_tables = [t.strip() for t in os.environ.get("LAYOUT_TABLES", "").split(",") if t.strip()]
    tables = args.tables or env_tables or DEFAULT_TABLES
    col_tables = {t.strip() for t in args.columns_for.split(",") if t.strip()}

    con = connect_iceberg()
    results: dict[str, dict] = {}
    any_warning = False
    for table in tables:
        try:
            files = live_data_files(con, table)
            stat = inspect_parquet_files(con, files, include_columns=(table in col_tables))
            results[table] = stat
            if stat["warnings"]:
                any_warning = True
        except Exception as e:
            results[table] = {"error": f"{type(e).__name__}: {e}"}
            any_warning = True

    md = format_markdown(results)
    print(md)
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_path:
        with open(summary_path, "a", encoding="utf-8") as f:
            f.write(md + "\n")

    if args.json_out:
        doc = {
            "checked_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "warehouse": os.environ.get("WAREHOUSE_PATH", ""),
            "tables": results,
        }
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump(doc, f, indent=2)

    return 1 if (args.strict and any_warning) else 0


if __name__ == "__main__":
    raise SystemExit(main())
