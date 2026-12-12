"""Offline unit tests for catalog/check_parquet_layout.py (no OneLake required)."""

from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path

import duckdb

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_parquet_layout as layout


class ParquetLayoutTests(unittest.TestCase):
    def test_inspect_local_parquet_and_markdown(self) -> None:
        con = duckdb.connect(":memory:")
        with tempfile.TemporaryDirectory() as tmp:
            p = os.path.join(tmp, "sample.parquet").replace("\\", "/")
            con.execute(
                f"""
                COPY (
                    SELECT i AS id, 'NSW1' AS region, (i % 10)::DOUBLE AS mw
                    FROM range(5000) t(i)
                ) TO '{p}' (FORMAT PARQUET, ROW_GROUP_SIZE 2500)
                """
            )
            stat = layout.inspect_parquet_files(con, [p], include_columns=True)

        self.assertEqual(stat["num_files"], 1)
        self.assertEqual(stat["total_rows"], 5000)
        self.assertGreaterEqual(stat["num_row_groups"], 1)
        self.assertEqual(stat["vorder_files"], 0)
        self.assertEqual(stat["warnings"], [])  # under LARGE_TABLE_ROWS (1M)
        self.assertIn("region", stat["columns"])
        self.assertGreater(stat["dict_coverage_pct"], 0.0)

        md = layout.format_markdown({"mart.fct_summary": stat})
        self.assertIn("mart.fct_summary", md)
        self.assertIn("Column encodings", md)
        self.assertIn("`region`", md)

    def test_flags_tiny_row_groups_on_large_table(self) -> None:
        con = duckdb.connect(":memory:")
        with tempfile.TemporaryDirectory() as tmp:
            p = os.path.join(tmp, "tiny_rg.parquet").replace("\\", "/")
            con.execute(
                f"""
                COPY (
                    SELECT i AS id, 'NSW1' AS region
                    FROM range(1000) t(i)
                ) TO '{p}' (FORMAT PARQUET, ROW_GROUP_SIZE 500)
                """
            )
            orig_large = layout.LARGE_TABLE_ROWS
            try:
                layout.LARGE_TABLE_ROWS = 500
                stat = layout.inspect_parquet_files(con, [p])
            finally:
                layout.LARGE_TABLE_ROWS = orig_large

        self.assertTrue(any("tiny row groups" in w for w in stat["warnings"]))


if __name__ == "__main__":
    unittest.main()
