"""Engine-neutral, object-store-neutral AEMO & reference file ingestion.

Downloads AEMO NEM reports, MMSDM archives, and DUID reference files, archives them as
gzipped CSVs / plain CSVs under `{FILES_PATH}/csv/`, and maintains the durable log at
`{FILES_PATH}/csv_archive_log.parquet`.

No query engine (no DuckDB, Polars, or Spark) and no Iceberg catalog dependency:
  - `obstore`         object-store I/O (OneLake abfss://, s3://, gs://, or local dir)
  - `pyarrow`         Parquet read/write for csv_archive_log.parquet
  - `python-calamine` Excel reader for AEMO's NEM Registration and Exemption List

Environment contract:
  FILES_PATH      Target root (abfss://..., s3://..., gs://..., or local dir; default /tmp)
  ONELAKE_TOKEN   Storage bearer token when FILES_PATH is abfss:// (optional if using other auth)
  download_limit  Max new files downloaded per feed per run (default 2)
  GITHUB_TOKEN    Optional GitHub API bearer token (raises rate limit from 60 to 5000 req/h)
"""

from __future__ import annotations

import csv
import gzip
import io
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
import zipfile
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import date, datetime, timedelta, timezone
from typing import Any

import obstore
from obstore.store import LocalStore, from_url
import pyarrow as pa
import pyarrow.parquet as pq
import python_calamine

USER_AGENT = "Mozilla/5.0 (dbt-aemo)"
LOG_PATH = "csv_archive_log.parquet"
BATCH_SIZE = 7
MAX_WORKERS = 8

LOG_SCHEMA = pa.schema([
    ("source_type", pa.string()),
    ("source_filename", pa.string()),
    ("archive_path", pa.string()),
    ("archived_at", pa.timestamp("us", tz="UTC")),
    ("row_count", pa.int64()),
    ("source_url", pa.string()),
    ("etag", pa.string()),
    ("csv_filename", pa.string()),
])

DUID_SOURCES = [
    # The units in the data that AEMO's registration list (below) doesn't have: closed
    # plant, DUIDs replaced by new ones, non-scheduled units. Generated from AEMO's MMSDM
    # registration history; its commits in aemo_data say how.
    (
        "duid_unregistered",
        "duid_unregistered",
        "https://raw.githubusercontent.com/djouallah/aemo_data/refs/heads/main/duid_unregistered.csv",
        "duid_unregistered.csv",
    ),
    (
        "duid_facilities",
        "facilities",
        "https://data.wa.aemo.com.au/datafiles/post-facilities/facilities.csv",
        "facilities.csv",
    ),
    (
        "duid_wa_energy",
        "WA_ENERGY",
        "https://raw.githubusercontent.com/djouallah/aemo_data/refs/heads/main/WA_ENERGY.csv",
        "WA_ENERGY.csv",
    ),
    (
        "duid_geo_data",
        "geo_data",
        "https://raw.githubusercontent.com/djouallah/aemo_data/refs/heads/main/geo_data.csv",
        "geo_data.csv",
    ),
]

MMSDM_REFERENCE = [
    ("duid_genunits", "GENUNITS", "genunits.csv"),
    ("duid_dualloc", "DUALLOC", "dualloc.csv"),
    ("duid_interconnector", "INTERCONNECTOR", "interconnector.csv"),
]

_HREF_RE = re.compile(r'HREF="([^"]+)"', re.IGNORECASE)
_ZIP_NAME_RE = re.compile(r'HREF="[^"]+/([^"]+\.zip)"', re.IGNORECASE)
_BR_RE = re.compile(r"<br\s*/?>", re.IGNORECASE)


def warn(msg: str) -> None:
    """Emit a warning surfaced on GitHub Actions workflow summaries."""
    print(f"::warning::{msg}", flush=True)


def open_store(root_path: str, bearer_token: str | None = None):
    """Open an obstore ObjectStore rooted at `root_path` (abfss://, s3://, gs://, or local)."""
    root = root_path.strip().rstrip("/")
    if not root:
        root = "/tmp"
    if "://" in root:
        kwargs: dict[str, Any] = {}
        scheme = root.split("://", 1)[0].lower()
        if scheme in ("abfss", "abfs", "az", "adl", "azure") and bearer_token:
            kwargs["bearer_token"] = bearer_token
        return from_url(root, **kwargs)
    os.makedirs(root, exist_ok=True)
    return LocalStore(prefix=root, mkdir=True)


def _to_utc_datetime(value: Any) -> datetime | None:
    if value is None:
        return None
    if isinstance(value, datetime):
        return value.astimezone(timezone.utc) if value.tzinfo else value.replace(tzinfo=timezone.utc)
    if isinstance(value, str):
        dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return dt.astimezone(timezone.utc) if dt.tzinfo else dt.replace(tzinfo=timezone.utc)
    return None


class ArchiveLog:
    """In-memory view of `{FILES_PATH}/csv_archive_log.parquet`."""

    def __init__(self, rows: list[dict[str, Any]] | None = None, existed: bool = False) -> None:
        self.rows: list[dict[str, Any]] = rows or []
        self.existed = existed
        self._archived: set[tuple[str, str]] = {
            (r["source_type"], r["source_filename"]) for r in self.rows
        }

    @classmethod
    def load(cls, store) -> "ArchiveLog":
        try:
            raw = bytes(obstore.get(store, LOG_PATH).bytes())
        except FileNotFoundError:
            return cls([], existed=False)

        table = pq.read_table(pa.BufferReader(raw))
        cols = table.column_names
        if "csv_filename" not in cols:
            # Never start an empty log over this one: it would be saved over the durable
            # log, the only source of truth, and every file downloaded again.
            raise RuntimeError(
                f"{LOG_PATH} has no csv_filename column ({', '.join(cols)}); "
                "refusing to replace the archive log"
            )

        rows: list[dict[str, Any]] = []
        for row in table.to_pylist():
            if row.get("csv_filename") is None:
                continue
            rows.append({
                "source_type": row.get("source_type"),
                "source_filename": row.get("source_filename"),
                "archive_path": row.get("archive_path"),
                "archived_at": _to_utc_datetime(row.get("archived_at")),
                "row_count": row.get("row_count"),
                "source_url": row.get("source_url"),
                "etag": row.get("etag"),
                "csv_filename": row.get("csv_filename"),
            })
        return cls(rows, existed=True)

    def save(self, store) -> None:
        columns = {field.name: [r.get(field.name) for r in self.rows] for field in LOG_SCHEMA}
        table = pa.Table.from_pydict(columns, schema=LOG_SCHEMA)
        sink = pa.BufferOutputStream()
        pq.write_table(table, sink)
        obstore.put(store, LOG_PATH, sink.getvalue().to_pybytes())
        self.existed = True

    def state(self) -> tuple[int, datetime | None]:
        timestamps = [r["archived_at"] for r in self.rows if r.get("archived_at") is not None]
        return len(self.rows), (max(timestamps) if timestamps else None)

    def has(self, source_type: str, source_filename: str) -> bool:
        return (source_type, source_filename) in self._archived

    def archived_filenames(self, source_type: str) -> set[str]:
        return {r["source_filename"] for r in self.rows if r["source_type"] == source_type}

    def newest_daily_date(self) -> str | None:
        dates = [
            r["source_filename"][13:21]
            for r in self.rows
            if r["source_type"] == "daily"
            and isinstance(r.get("source_filename"), str)
            and r["source_filename"].startswith("PUBLIC_DAILY_")
            and len(r["source_filename"]) >= 21
        ]
        return max(dates) if dates else None

    def is_fresh(self, source_type: str, now: datetime | None = None) -> bool:
        cutoff = (now or datetime.now(timezone.utc)) - timedelta(hours=24)
        return any(
            r["source_type"] == source_type
            and r.get("archived_at") is not None
            and r["archived_at"] > cutoff
            for r in self.rows
        )

    def append(
        self,
        source_type: str,
        source_filename: str,
        archive_path: str,
        archived_at: datetime,
        source_url: str,
        csv_filename: str,
    ) -> None:
        self.rows.append({
            "source_type": source_type,
            "source_filename": source_filename,
            "archive_path": archive_path,
            "archived_at": archived_at,
            "row_count": None,
            "source_url": source_url,
            "etag": None,
            "csv_filename": csv_filename,
        })
        self._archived.add((source_type, source_filename))

    def replace_source_type(
        self,
        source_type: str,
        source_filename: str,
        archive_path: str,
        archived_at: datetime,
        source_url: str,
        csv_filename: str,
    ) -> None:
        self.rows = [r for r in self.rows if r["source_type"] != source_type]
        self._archived = {(st, fn) for st, fn in self._archived if st != source_type}
        self.append(source_type, source_filename, archive_path, archived_at, source_url, csv_filename)


def fetch_bytes(
    url: str,
    headers: dict[str, str] | None = None,
    timeout: int = 60,
    retries: int = 3,
) -> bytes:
    """GET `url`, retrying transient 5xx/429/network errors; 4xx fails immediately."""
    req_headers = {"User-Agent": USER_AGENT}
    if headers:
        req_headers.update(headers)
    req = urllib.request.Request(url, headers=req_headers)
    for attempt in range(retries):
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read()
        except urllib.error.HTTPError as e:
            if attempt < retries - 1 and (e.code >= 500 or e.code == 429):
                time.sleep(2 ** attempt)
                continue
            raise
        except (urllib.error.URLError, TimeoutError, ConnectionError):
            if attempt < retries - 1:
                time.sleep(2 ** attempt)
                continue
            raise
    raise AssertionError("unreachable")


def extract_zip_to_gzipped_csvs(zip_bytes: bytes, url: str) -> list[tuple[str, bytes]]:
    """Extract CSVs from a downloaded ZIP (including nested ZIP-of-ZIPs) into gzipped bytes."""
    results: list[tuple[str, bytes]] = []
    nested: list[bytes] = []
    with zipfile.ZipFile(io.BytesIO(zip_bytes)) as z:
        for name in z.namelist():
            upper = name.upper()
            if upper.endswith(".CSV"):
                # '#': the monthly archive's member names carry it since 2024-08.
                safe_name = name.replace("/", "_").replace("#", "_")
                gz_name = safe_name + ".gz"
                results.append((gz_name, gzip.compress(z.read(name))))
            elif upper.endswith(".ZIP"):
                with zipfile.ZipFile(io.BytesIO(z.read(name))) as inner:
                    nested.extend(
                        inner.read(n) for n in inner.namelist() if n.upper().endswith(".CSV")
                    )
    if nested:
        # A weekly archive is a zip of several hundred one-interval zips: their CSVs are
        # kept as one file named after the archive. Each keeps its own C and I rows,
        # which the readers filter on anyway.
        csv_name = url.rsplit("/", 1)[-1].rsplit(".", 1)[0] + ".CSV"
        results.append((csv_name + ".gz", gzip.compress(b"\n".join(nested))))
    return results


def download_and_extract(url: str) -> list[tuple[str, bytes]]:
    """Download ZIP from `url` and return `[(gz_name, gz_bytes), ...]`. Thread-safe."""
    return extract_zip_to_gzipped_csvs(fetch_bytes(url, timeout=60), url)


def mmsdm_url(table: str, year: int, month: int) -> str:
    """A table's monthly file in AEMO's MMSDM archive. The file name changed in 2024-08."""
    stamp = f"{year}{month:02d}010000"
    name = (
        f"PUBLIC_DVD_{table}_{stamp}"
        if (year, month) < (2024, 8)
        else f"PUBLIC_ARCHIVE%23{table}%23FILE01%23{stamp}"
    )
    return (
        "https://nemweb.com.au/Data_Archive/Wholesale_Electricity/MMSDM/"
        f"{year}/MMSDM_{year}_{month:02d}/MMSDM_Historical_Data_SQLLoader/DATA/{name}.zip"
    )


def months_to_download(log: ArchiveLog, table: str, source_type: str) -> list[tuple[str, str]]:
    """(url, source_filename) of the months 2018-01 to 2026-08 missing from `log`, newest first."""
    archived = log.archived_filenames(source_type)
    months = sorted(
        ((y, m) for y in range(2018, 2027) for m in range(1, 13) if (y, m) <= (2026, 8)),
        reverse=True,
    )
    return [
        (mmsdm_url(table, y, m), f"{table}_{y}{m:02d}010000")
        for y, m in months
        if f"{table}_{y}{m:02d}010000" not in archived
    ]


def parse_nemweb_html(
    html: str,
    url: str,
    line_pattern: re.Pattern[str],
    limit: int | None = None,
) -> list[tuple[str, str]]:
    """Parse a nemweb HTML directory listing into `[(full_url, filename_stem), ...]`."""
    host = "/".join(url.split("/", 3)[:3])
    items: list[tuple[str, str]] = []
    for line in _BR_RE.split(html):
        if not line_pattern.search(line):
            continue
        href_match = _HREF_RE.search(line)
        zip_match = _ZIP_NAME_RE.search(line)
        if not href_match or not zip_match:
            continue
        full_url = f"{host}{href_match.group(1)}"
        filename = zip_match.group(1).split(".", 1)[0]
        items.append((full_url, filename))
    if limit is not None:
        items.sort(key=lambda pair: pair[0], reverse=True)
        items = items[:limit]
    return items


def list_nemweb(
    url: str,
    line_pattern: str,
    limit: int | None = None,
) -> tuple[list[tuple[str, str]], bool]:
    """List matching zips in a nemweb directory. Warns and returns ([], False) on failure."""
    try:
        html = fetch_bytes(url, timeout=60).decode("utf-8", errors="replace")
        return parse_nemweb_html(html, url, re.compile(line_pattern), limit=limit), True
    except Exception as e:
        warn(f"{url} could not be listed, nothing downloaded from it this run: {e}")
        return [], False


def select_to_download(
    listed: list[tuple[str, str]],
    log: ArchiveLog,
    source_type: str,
    download_limit: int,
    min_filename: str | None = None,
) -> list[tuple[str, str]]:
    """Unarchived `(full_url, filename)` entries from `listed`, newest filename first."""
    seen: set[str] = set()
    pending: list[tuple[str, str]] = []
    for full_url, filename in listed:
        if filename in seen:
            continue
        if min_filename is not None and filename < min_filename:
            continue
        if log.has(source_type, filename):
            continue
        seen.add(filename)
        pending.append((full_url, filename))
    pending.sort(key=lambda pair: pair[1], reverse=True)
    return pending[:download_limit]


def process_downloads(
    store,
    log: ArchiveLog,
    rows: list[tuple[str, str]],
    source_type: str,
    subfolder: str,
) -> None:
    """Download, extract, and upload in batches of BATCH_SIZE, checkpointing the log each batch."""
    for i in range(0, len(rows), BATCH_SIZE):
        batch = rows[i:i + BATCH_SIZE]
        extracted: list[tuple[str, str, bytes, str]] = []
        with ThreadPoolExecutor(max_workers=MAX_WORKERS) as executor:
            future_to_meta = {
                executor.submit(download_and_extract, url): (url, src_fn)
                for url, src_fn in batch
            }
            for future in as_completed(future_to_meta):
                url, src_fn = future_to_meta[future]
                try:
                    for gz_name, gz_bytes in future.result():
                        extracted.append((src_fn, gz_name, gz_bytes, url))
                except Exception as e:
                    print(f"  WARN: skipping {src_fn}: {e}", flush=True)

        if not extracted:
            continue

        # Upload in parallel; storage errors intentionally raise rather than warn.
        with ThreadPoolExecutor(max_workers=MAX_WORKERS) as executor:
            uploads = {
                executor.submit(
                    obstore.put, store, f"csv/{subfolder}/{gz_name}", gz_bytes
                ): (src_fn, gz_name, url)
                for src_fn, gz_name, gz_bytes, url in extracted
            }
            now = datetime.now(timezone.utc)
            for future in as_completed(uploads):
                src_fn, gz_name, url = uploads[future]
                future.result()
                csv_base = (
                    gz_name.removesuffix(".gz").removesuffix(".CSV").removesuffix(".csv")
                )
                log.append(
                    source_type=source_type,
                    source_filename=src_fn,
                    archive_path=f"/{subfolder}/{gz_name}",
                    archived_at=now,
                    source_url=url,
                    csv_filename=csv_base,
                )
        log.save(store)


def normalize_csv_bytes(raw_bytes: bytes) -> bytes:
    """Normalize a downloaded CSV to clean UTF-8 with ragged rows padded to header width."""
    text = raw_bytes.decode("utf-8-sig", errors="replace")
    reader = csv.reader(io.StringIO(text, newline=""))
    out = io.StringIO(newline="")
    writer = csv.writer(out, lineterminator="\n")
    header = None
    for row in reader:
        if not row or all(cell == "" for cell in row):
            continue
        if header is None:
            header = [c.strip() for c in row]
            writer.writerow(header)
            continue
        width = len(header)
        if len(row) < width:
            row = row + [""] * (width - len(row))
        elif len(row) > width:
            row = row[:width]
        writer.writerow(row)
    return out.getvalue().encode("utf-8")


def extract_mmsdm_csv_bytes(zip_bytes: bytes) -> bytes:
    """Extract an MMSDM reference ZIP: drop C row, use I row[4:] as header, keep D rows[4:]."""
    with zipfile.ZipFile(io.BytesIO(zip_bytes)) as z:
        csv_names = [n for n in z.namelist() if n.upper().endswith(".CSV")]
        if not csv_names:
            raise RuntimeError("MMSDM ZIP contained no CSV file")
        raw = z.read(csv_names[0]).decode("utf-8-sig", errors="replace")

    reader = csv.reader(io.StringIO(raw, newline=""))
    _comment = next(reader, None)
    header_row = next(reader, None)
    if not header_row or len(header_row) <= 4:
        raise RuntimeError("MMSDM CSV missing I header row")
    header = [c.strip() for c in header_row[4:]]
    width = len(header)

    out = io.StringIO(newline="")
    writer = csv.writer(out, lineterminator="\n")
    writer.writerow(header)
    for row in reader:
        if not row or row[0] != "D":
            continue
        vals = row[4:4 + width]
        if len(vals) < width:
            vals = vals + [""] * (width - len(vals))
        writer.writerow(vals)
    return out.getvalue().encode("utf-8")


def _cell_to_str(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, float):
        return str(int(value)) if value.is_integer() else str(value)
    if isinstance(value, (datetime, date)):
        return value.isoformat()
    return str(value)


def extract_registration_csv_bytes(xlsx_bytes: bytes) -> bytes:
    """Read 'PU and Scheduled Loads' sheet from AEMO registration workbook, filtering DUID not null."""
    wb = python_calamine.CalamineWorkbook.from_filelike(io.BytesIO(xlsx_bytes))
    rows = wb.get_sheet_by_name("PU and Scheduled Loads").to_python(skip_empty_area=True)
    if not rows:
        raise RuntimeError("Registration sheet 'PU and Scheduled Loads' is empty")

    header_idx = 0
    for idx, row in enumerate(rows):
        if any(str(c).strip() == "DUID" for c in row if c is not None):
            header_idx = idx
            break
    header = [_cell_to_str(c).strip() for c in rows[header_idx]]
    if "DUID" not in header:
        raise RuntimeError(f"Registration sheet has no DUID column: {header}")
    duid_col = header.index("DUID")
    width = len(header)

    out = io.StringIO(newline="")
    writer = csv.writer(out, lineterminator="\n")
    writer.writerow(header)
    for raw_row in rows[header_idx + 1:]:
        vals = [_cell_to_str(c) for c in raw_row[:width]]
        if len(vals) < width:
            vals.extend([""] * (width - len(vals)))
        if vals[duid_col].strip() == "":
            continue
        writer.writerow(vals)
    return out.getvalue().encode("utf-8")


def _has_dirty_csv_header(store, path: str) -> bool:
    """Return True if the stored CSV is missing, empty, or has untrimmed header names."""
    try:
        head = bytes(obstore.get_range(store, path, start=0, end=2048)).decode(
            "utf-8-sig", errors="replace"
        )
    except FileNotFoundError:
        return True
    first_line = head.splitlines()[0] if head else ""
    header = next(csv.reader(io.StringIO(first_line)), [])
    return not header or any(col != col.strip() for col in header)


def run_ingestion(
    root_path: str | None = None,
    download_limit: int | None = None,
    bearer_token: str | None = None,
    github_token: str | None = None,
) -> None:
    if root_path is None:
        root_path = os.environ.get("FILES_PATH", "/tmp")
    if download_limit is None:
        download_limit = int(os.environ.get("download_limit", "2"))
    if bearer_token is None:
        bearer_token = os.environ.get("ONELAKE_TOKEN") or None
    if github_token is None:
        github_token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or None

    store = open_store(root_path, bearer_token=bearer_token)
    log = ArchiveLog.load(store)
    initial_state = log.state()

    gh_headers = {"Authorization": f"Bearer {github_token}"} if github_token else None

    # =========================================================================
    # DAILY REPORTS (SCADA + PRICE)
    # =========================================================================
    newest_daily = log.newest_daily_date()
    yesterday = (datetime.now(timezone(timedelta(hours=10))) - timedelta(days=1)).strftime("%Y%m%d")
    if newest_daily and newest_daily >= yesterday:
        print(
            f"  daily: the log has the file of {newest_daily}, nothing new before the next one; not listed",
            flush=True,
        )
        daily_web: list[tuple[str, str]] = []
        daily_listed = False
    else:
        daily_web, daily_listed = list_nemweb(
            "https://nemweb.com.au/Reports/Current/Daily_Reports/",
            r"PUBLIC_DAILY.*\.zip",
        )

    aemo_new = sum(1 for _, fn in daily_web if not log.has("daily", fn))
    caught_up = daily_listed and aemo_new < download_limit

    if caught_up:
        seen_daily = {fn for _, fn in daily_web}
        for year in range(2018, datetime.now(timezone.utc).year + 1):
            try:
                api_url = (
                    f"https://api.github.com/repos/djouallah/aemo_data/contents/data/archive/{year}"
                )
                entries = json.loads(fetch_bytes(api_url, headers=gh_headers, timeout=60))
                for entry in entries:
                    name = entry.get("name", "")
                    if not (name.startswith("PUBLIC_DAILY") and name.endswith(".zip")):
                        continue
                    stem = name.split(".", 1)[0]
                    if stem in seen_daily:
                        continue
                    seen_daily.add(stem)
                    daily_web.append((entry["download_url"], stem))
            except Exception as e:
                print(
                    f"  WARN: GitHub backfill listing for {year} unavailable, skipping it: {e}",
                    flush=True,
                )

    daily_to_download = select_to_download(daily_web, log, "daily", download_limit)
    if daily_to_download:
        process_downloads(store, log, daily_to_download, "daily", "daily")

    # =========================================================================
    # INTRADAY SCADA
    # =========================================================================
    scada_web, _ = list_nemweb(
        "https://nemweb.com.au/Reports/Current/Dispatch_SCADA/",
        r"PUBLIC_DISPATCHSCADA",
        limit=500,
    )
    scada_to_download = select_to_download(scada_web, log, "scada_today", download_limit)
    if scada_to_download:
        process_downloads(store, log, scada_to_download, "scada_today", "scada_today")

    # =========================================================================
    # INTRADAY PRICE (DISPATCHIS)
    # =========================================================================
    price_web, _ = list_nemweb(
        "https://nemweb.com.au/Reports/Current/DispatchIS_Reports/",
        r"PUBLIC_DISPATCHIS_.*\.zip",
        limit=500,
    )
    price_to_download = select_to_download(price_web, log, "price_today", download_limit)
    if price_to_download:
        process_downloads(store, log, price_to_download, "price_today", "price_today")

    # =========================================================================
    # INTERCONNECTOR HISTORY (AEMO's monthly archive, a finite backfill)
    # =========================================================================
    if caught_up:
        interconnector_months = months_to_download(
            log, "DISPATCHINTERCONNECTORRES", "interconnector_monthly"
        )
        if interconnector_months:
            process_downloads(
                store,
                log,
                interconnector_months[:download_limit],
                "interconnector_monthly",
                "interconnector_monthly",
            )

    # =========================================================================
    # ROOFTOP SOLAR (current, monthly backfill, weekly archives)
    # =========================================================================
    rooftop_web, _ = list_nemweb(
        "https://nemweb.com.au/Reports/Current/ROOFTOP_PV/ACTUAL/",
        r"PUBLIC_ROOFTOP_PV_ACTUAL_MEASUREMENT_.*\.zip",
        limit=700,
    )
    rooftop_to_download = select_to_download(rooftop_web, log, "rooftop_today", download_limit)
    if rooftop_to_download:
        process_downloads(store, log, rooftop_to_download, "rooftop_today", "rooftop_today")

    if caught_up:
        rooftop_months = months_to_download(log, "ROOFTOP_PV_ACTUAL", "rooftop_monthly")
        if rooftop_months:
            process_downloads(
                store,
                log,
                rooftop_months[:download_limit],
                "rooftop_monthly",
                "rooftop_monthly",
            )

        rooftop_weeks_web, _ = list_nemweb(
            "https://nemweb.com.au/Reports/Archive/ROOFTOP_PV/ACTUAL/",
            r"PUBLIC_ROOFTOP_PV_ACTUAL_MEASUREMENT_.*\.zip",
        )
        rooftop_weeks = select_to_download(
            rooftop_weeks_web,
            log,
            "rooftop_weekly",
            download_limit,
            min_filename="PUBLIC_ROOFTOP_PV_ACTUAL_MEASUREMENT_20260827",
        )
        if rooftop_weeks:
            process_downloads(store, log, rooftop_weeks, "rooftop_weekly", "rooftop_weekly")

    # =========================================================================
    # DUID REFERENCE DATA (skip each file if downloaded less than 24 hours ago)
    # =========================================================================
    def record_duid(source_type: str, source_filename: str, url: str, csv_filename: str) -> None:
        log.replace_source_type(
            source_type=source_type,
            source_filename=source_filename,
            archive_path=f"/duid/{csv_filename}",
            archived_at=datetime.now(timezone.utc),
            source_url=url,
            csv_filename=csv_filename.rsplit(".", 1)[0],
        )

    for source_type, source_filename, url, csv_filename in DUID_SOURCES:
        if log.is_fresh(source_type):
            continue
        try:
            clean = normalize_csv_bytes(fetch_bytes(url, timeout=60))
        except Exception as e:
            warn(f"{csv_filename} unavailable, keeping the previous copy: {e}")
            continue
        obstore.put(store, f"csv/duid/{csv_filename}", clean)
        record_duid(source_type, source_filename, url, csv_filename)

    for source_type, table, csv_filename in MMSDM_REFERENCE:
        if log.is_fresh(source_type):
            continue
        now_utc = datetime.now(timezone.utc)
        zip_bytes: bytes | None = None
        picked_url = ""
        picked_ym = (0, 0)
        try:
            for back in (1, 2, 3):
                year, month = divmod(now_utc.year * 12 + now_utc.month - 1 - back, 12)
                month += 1
                url = mmsdm_url(table, year, month)
                try:
                    zip_bytes = fetch_bytes(url, timeout=60)
                    picked_url = url
                    picked_ym = (year, month)
                    break
                except urllib.error.HTTPError as e:
                    if e.code != 404 or back == 3:
                        raise
            assert zip_bytes is not None
            clean = extract_mmsdm_csv_bytes(zip_bytes)
        except Exception as e:
            warn(f"{csv_filename} unavailable, keeping the previous copy: {e}")
            continue
        obstore.put(store, f"csv/duid/{csv_filename}", clean)
        year, month = picked_ym
        record_duid(source_type, f"{table}_{year}{month:02d}", picked_url, csv_filename)
        print(f"  MMSDM {table}: {year}-{month:02d}", flush=True)

    if not log.is_fresh("duid_registration") or _has_dirty_csv_header(
        store, "csv/duid/registration.csv"
    ):
        try:
            api = "https://api.github.com/repos/djouallah/aemo_data/contents/data/duid/registration"
            listing = json.loads(fetch_bytes(api, headers=gh_headers, timeout=60))
            latest = max(
                (f for f in listing if f["name"].startswith("NEM-Registration")),
                key=lambda f: f["name"],
            )
            xlsx_bytes = fetch_bytes(latest["download_url"], timeout=120)
            clean = extract_registration_csv_bytes(xlsx_bytes)
        except Exception as e:
            warn(f"AEMO registration list unavailable, keeping the previous registration.csv: {e}")
        else:
            obstore.put(store, "csv/duid/registration.csv", clean)
            record_duid(
                "duid_registration",
                latest["name"].rsplit(".", 1)[0],
                latest["download_url"],
                "registration.csv",
            )
            print(f"  DUID registration list: {latest['name']}", flush=True)

    # =========================================================================
    # Save durable archive log if created or changed
    # =========================================================================
    if not log.existed or log.state() != initial_state:
        log.save(store)
        print(f"  saved {LOG_PATH} ({len(log.rows)} rows)", flush=True)
    else:
        print("  no new files archived", flush=True)


def main() -> int:
    run_ingestion()
    return 0


if __name__ == "__main__":
    sys.exit(main())
