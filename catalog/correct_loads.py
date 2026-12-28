"""Once: turn the sign of the loads' stored rows in the mart tables.

AEMO publishes what a load consumes (a pump, a battery's charging side before 2024) as a
positive MW. fct_summary stored it as published until 2026-12-28, so it counted as output. The
model now writes it negative, but its merge never changes a stored row: this corrects the rows
written before, in place, for the units dim_duid says are loads (IsLoad).

  mart.fct_summary          mw = -mw, a year at a time
  mart.fct_summary_daily    the output moves to the charging; no revenue
  mart.fct_summary_hourly   output alone: the loads' rows are deleted

Every statement touches only rows still on the old sign, so running it again changes nothing,
and a run that stopped half way is finished by the next one. The snapshot each table had
before is printed: expiry keeps it for about a day (catalog/maintain.py).

Runs after the dbt steps of process_data.yml (workflow_dispatch input `correct_loads`), so no
load is writing the same tables.
"""

import sys
import time

from rebuild_table import connect

SUMMARY, DAILY, HOURLY = (f"catalog.mart.{t}" for t in ("fct_summary", "fct_summary_daily", "fct_summary_hourly"))


def scalar(con, sql):
    return con.execute(sql).fetchone()[0]


def main():
    con = connect()
    loads = [r[0] for r in con.execute("SELECT DUID FROM catalog.mart.dim_duid WHERE IsLoad ORDER BY DUID").fetchall()]
    if not loads:
        print("::error::dim_duid has no load: is it built with IsLoad?")
        return 1
    print(f"{len(loads)} loads: {' '.join(loads)}", flush=True)
    units = "DUID IN (" + ", ".join("'" + d.replace("'", "''") + "'" for d in loads) + ")"

    for table in (SUMMARY, DAILY, HOURLY):
        snapshot = con.execute(
            f"SELECT snapshot_id, timestamp_ms FROM iceberg_snapshots({table}) ORDER BY sequence_number DESC LIMIT 1").fetchone()
        print(f"{table}: snapshot before {snapshot}", flush=True)

    first, last = con.execute(f"SELECT year(min(date)), year(max(date)) FROM {DAILY}").fetchone()
    # fct_summary holds the day still filling, which the daily table does not.
    for year in range(first, last + 2):
        where = f"date >= DATE '{year}-01-01' AND date < DATE '{year + 1}-01-01' AND mw > 0 AND {units}"
        started = time.time()
        rows = scalar(con, f"SELECT count(*) FROM {SUMMARY} WHERE {where}")
        if rows:
            con.execute(f"UPDATE {SUMMARY} SET mw = -mw WHERE {where}")
        print(f"{SUMMARY} {year}: {rows:,} rows, {time.time() - started:.0f} s", flush=True)

    where = f"output_mwh > 0 AND {units}"
    print(f"{DAILY}: {scalar(con, f'SELECT count(*) FROM {DAILY} WHERE {where}'):,} rows", flush=True)
    con.execute(
        f"UPDATE {DAILY} SET charging_mwh = charging_mwh - output_mwh, output_mwh = 0, revenue = 0, "
        f"mwh = CAST(charging_mwh - output_mwh AS DECIMAL(18, 4)) WHERE {where}")

    print(f"{HOURLY}: {scalar(con, f'SELECT count(*) FROM {HOURLY} WHERE {units}'):,} rows", flush=True)
    con.execute(f"DELETE FROM {HOURLY} WHERE {units}")

    left = {
        SUMMARY: scalar(con, f"SELECT count(*) FROM {SUMMARY} WHERE mw > 0 AND {units}"),
        DAILY: scalar(con, f"SELECT count(*) FROM {DAILY} WHERE {where}"),
        HOURLY: scalar(con, f"SELECT count(*) FROM {HOURLY} WHERE {units}"),
    }
    print(f"left on the old sign: {left}")
    if any(left.values()):
        print("::error::some rows are still on the old sign, see above")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
