"""Unit tests for engine-neutral ingestion (`ingestion/ingest.py`)."""

from __future__ import annotations

import gzip
import io
import re
import tempfile
import unittest
import zipfile
from datetime import datetime, timedelta, timezone
from pathlib import Path
import sys

import obstore
import pyarrow as pa
import pyarrow.parquet as pq

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ingest


def _make_zip(members: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        for name, data in members.items():
            z.writestr(name, data)
    return buf.getvalue()


def _make_minimal_xlsx(sheet_name: str, rows: list[list[str | int | float | None]]) -> bytes:
    """Build a minimal valid OOXML .xlsx workbook in memory (no extra deps)."""
    def col_letter(idx: int) -> str:
        s = ""
        n = idx + 1
        while n:
            n, r = divmod(n - 1, 26)
            s = chr(65 + r) + s
        return s

    row_xml = []
    for r_idx, row in enumerate(rows, start=1):
        cells = []
        for c_idx, val in enumerate(row):
            if val is None:
                continue
            ref = f"{col_letter(c_idx)}{r_idx}"
            if isinstance(val, (int, float)):
                cells.append(f'<c r="{ref}"><v>{val}</v></c>')
            else:
                escaped = (
                    str(val)
                    .replace("&", "&amp;")
                    .replace("<", "&lt;")
                    .replace(">", "&gt;")
                )
                cells.append(f'<c r="{ref}" t="inlineStr"><is><t>{escaped}</t></is></c>')
        row_xml.append(f'<row r="{r_idx}">{"".join(cells)}</row>')

    sheet_xml = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
        f'<sheetData>{"".join(row_xml)}</sheetData></worksheet>'
    )
    workbook_xml = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        f'<sheets><sheet name="{sheet_name}" sheetId="1" r:id="rId1"/></sheets></workbook>'
    )
    workbook_rels = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" '
        'Target="worksheets/sheet1.xml"/></Relationships>'
    )
    root_rels = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" '
        'Target="xl/workbook.xml"/></Relationships>'
    )
    content_types = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '<Override PartName="/xl/worksheets/sheet1.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        '</Types>'
    )
    return _make_zip({
        "[Content_Types].xml": content_types.encode(),
        "_rels/.rels": root_rels.encode(),
        "xl/workbook.xml": workbook_xml.encode(),
        "xl/_rels/workbook.xml.rels": workbook_rels.encode(),
        "xl/worksheets/sheet1.xml": sheet_xml.encode(),
    })


class IngestTests(unittest.TestCase):
    def test_archive_log_roundtrip_and_gating(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = ingest.open_store(tmp)
            log = ingest.ArchiveLog.load(store)
            self.assertEqual(log.rows, [])

            now = datetime(2026, 12, 12, 2, 0, tzinfo=timezone.utc)
            log.append(
                "daily",
                "PUBLIC_DAILY_202612110000_20261212040501",
                "/daily/PUBLIC_DAILY_202612110000.CSV.gz",
                now,
                "https://example.com/daily.zip",
                "PUBLIC_DAILY_202612110000",
            )
            log.replace_source_type(
                "duid_geo_data",
                "geo_data",
                "/duid/geo_data.csv",
                now - timedelta(hours=25),
                "https://example.com/geo_data.csv",
                "geo_data",
            )
            log.save(store)

            reloaded = ingest.ArchiveLog.load(store)
            self.assertEqual(len(reloaded.rows), 2)
            self.assertEqual(reloaded.newest_daily_date(), "20261211")
            self.assertTrue(reloaded.has("daily", "PUBLIC_DAILY_202612110000_20261212040501"))
            self.assertFalse(reloaded.is_fresh("duid_geo_data", now=now))
            self.assertTrue(reloaded.is_fresh("daily", now=now))

            # Replacing a DUID source drops the prior row for that source_type.
            reloaded.replace_source_type(
                "duid_geo_data",
                "geo_data",
                "/duid/geo_data.csv",
                now,
                "https://example.com/geo_data.csv",
                "geo_data",
            )
            self.assertEqual(len(reloaded.rows), 2)
            self.assertTrue(reloaded.is_fresh("duid_geo_data", now=now))

    def test_archive_log_refuses_missing_csv_filename(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = ingest.open_store(tmp)
            bad = pa.table({"source_type": ["daily"], "source_filename": ["x"]})
            sink = pa.BufferOutputStream()
            pq.write_table(bad, sink)
            obstore.put(store, ingest.LOG_PATH, sink.getvalue().to_pybytes())
            with self.assertRaises(RuntimeError):
                ingest.ArchiveLog.load(store)

    def test_open_store_onelake_abfss(self) -> None:
        store = ingest.open_store(
            "abfss://ws123@onelake.dfs.fabric.microsoft.com/lh456/Files",
            bearer_token="tok",
        )
        self.assertEqual(store.prefix, "lh456/Files")
        self.assertEqual(store.config.get("use_fabric_endpoint"), "true")
        self.assertEqual(store.config.get("token"), "tok")

    def test_parse_nemweb_html_and_select(self) -> None:
        html = (
            '<A HREF="/Reports/Current/Daily_Reports/PUBLIC_DAILY_202612100000_01.zip">a</A><br>'
            '<A HREF="/Reports/Current/Daily_Reports/PUBLIC_DAILY_202612110000_02.zip">b</A><br>'
            '<A HREF="/Reports/Current/Daily_Reports/OTHER_FILE.zip">c</A><br>'
        )
        listed = ingest.parse_nemweb_html(
            html,
            "https://nemweb.com.au/Reports/Current/Daily_Reports/",
            re.compile(r"PUBLIC_DAILY.*\.zip"),
        )
        self.assertEqual(
            listed,
            [
                (
                    "https://nemweb.com.au/Reports/Current/Daily_Reports/PUBLIC_DAILY_202612100000_01.zip",
                    "PUBLIC_DAILY_202612100000_01",
                ),
                (
                    "https://nemweb.com.au/Reports/Current/Daily_Reports/PUBLIC_DAILY_202612110000_02.zip",
                    "PUBLIC_DAILY_202612110000_02",
                ),
            ],
        )
        log = ingest.ArchiveLog()
        picked = ingest.select_to_download(listed, log, "daily", download_limit=1)
        self.assertEqual(picked, [listed[1]])

    def test_extract_zip_sanitizes_and_joins_nested(self) -> None:
        raw = _make_zip({"sub/PUBLIC#FILE#01.CSV": b"C,header\nD,1\n"})
        out = ingest.extract_zip_to_gzipped_csvs(raw, "https://example.com/a.zip")
        self.assertEqual(len(out), 1)
        name, gz = out[0]
        self.assertEqual(name, "sub_PUBLIC_FILE_01.CSV.gz")
        self.assertEqual(gzip.decompress(gz), b"C,header\nD,1\n")

        inner1 = _make_zip({"i1.CSV": b"D,1"})
        inner2 = _make_zip({"i2.CSV": b"D,2"})
        outer = _make_zip({"a.zip": inner1, "b.zip": inner2})
        out_nested = ingest.extract_zip_to_gzipped_csvs(
            outer, "https://example.com/PUBLIC_ROOFTOP_20260903.zip"
        )
        self.assertEqual(len(out_nested), 1)
        name, gz = out_nested[0]
        self.assertEqual(name, "PUBLIC_ROOFTOP_20260903.CSV.gz")
        self.assertEqual(gzip.decompress(gz), b"D,1\nD,2")

    def test_extract_mmsdm_csv(self) -> None:
        csv_body = (
            "C,NEMP.WORLD,GENUNITS,2026/11/01\n"
            "I,PARTICIPANT_REGISTRATION,GENUNITS,2,GENSETID , CO2E_EMISSIONS_FACTOR \n"
            "D,PARTICIPANT_REGISTRATION,GENUNITS,2,G1,0.5\n"
            "D,PARTICIPANT_REGISTRATION,GENUNITS,2,G2,\n"
            "C,END OF REPORT,5\n"
        ).encode()
        out = ingest.extract_mmsdm_csv_bytes(_make_zip({"GENUNITS.CSV": csv_body}))
        self.assertEqual(
            out.decode(),
            "GENSETID,CO2E_EMISSIONS_FACTOR\nG1,0.5\nG2,\n",
        )

    def test_normalize_csv_pads_ragged_rows(self) -> None:
        raw = b"\xef\xbb\xbfDUID , Region ,Cap \nA1,NSW1\n\nB1,QLD1,100,extra\n"
        self.assertEqual(
            ingest.normalize_csv_bytes(raw).decode(),
            "DUID,Region,Cap\nA1,NSW1,\nB1,QLD1,100\n",
        )

    def test_extract_registration_xlsx(self) -> None:
        xlsx = _make_minimal_xlsx(
            "PU and Scheduled Loads",
            [
                ["Participant", "Region", "DUID", "Reg Cap generation (MW)", "Maximum storage capacity "],
                ["Origin", "NSW1", "ER01", 720.0, 6.0],
                ["SkipMe", "NSW1", None, 10.0, None],
                ["SkipBlank", "NSW1", "  ", 10.0, None],
            ],
        )
        out = ingest.extract_registration_csv_bytes(xlsx).decode()
        self.assertEqual(
            out,
            "Participant,Region,DUID,Reg Cap generation (MW),Maximum storage capacity\n"
            "Origin,NSW1,ER01,720,6\n",
        )

    def test_has_dirty_csv_header(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = ingest.open_store(tmp)
            self.assertTrue(ingest._has_dirty_csv_header(store, "csv/duid/registration.csv"))

            obstore.put(
                store,
                "csv/duid/registration.csv",
                b"DUID,Maximum storage capacity \nADPBA1,6\n",
            )
            self.assertTrue(ingest._has_dirty_csv_header(store, "csv/duid/registration.csv"))

            obstore.put(
                store,
                "csv/duid/registration.csv",
                b"DUID,Maximum storage capacity\nADPBA1,6\n",
            )
            self.assertFalse(ingest._has_dirty_csv_header(store, "csv/duid/registration.csv"))


if __name__ == "__main__":
    unittest.main()
