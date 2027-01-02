"""Restore one catalog table to its last readable version.

For a table the catalog cannot load because its newest metadata.json is empty. That file is
removed, so the version before it is the newest again; if the catalog still cannot load the
table, that version's content is written under the removed name.

Unlike rebuild_table.py it drops nothing. A batch whose commit failed is not in
landing.processed_files, so the dbt run that follows reads its files again.

It changes nothing and exits non-zero unless all of these hold:
  - loadTable answers 400 or 500 (not 401, 404, 429, ...)
  - the newest metadata.json is 0 bytes
  - the version before it is valid metadata of this same table

Usage (process_data.yml, workflow_dispatch input `repair`):
    REPAIR_TABLE=fct_scada python catalog/repair_table.py
"""

import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

from iceberg_tables import TABLES

VERSION = re.compile(r"^(\d+)-[^/]+\.metadata\.json$")


class Refused(Exception):
    """A condition for the repair does not hold."""


class Store:
    """The catalog's loadTable and the table's metadata folder in OneLake."""

    def __init__(self, table):
        self.schema, self.tbl = table.split(".", 1)
        self.warehouse = os.environ["WAREHOUSE_PATH"]  # "{workspace_id}/{lakehouse_id}"
        self.endpoint = os.environ["ONELAKE_ENDPOINT"]
        self.token = os.environ["ONELAKE_TOKEN"]
        self.folder = f"Tables/{self.schema}/{self.tbl}/metadata"

    def _http(self, method, url, headers=None, data=None):
        h = {"Authorization": f"Bearer {self.token}", "x-ms-version": "2023-11-03", **(headers or {})}
        req = urllib.request.Request(url, method=method, headers=h, data=data)
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.read(), r.headers

    def _file(self, host, name):
        return f"https://onelake.{host}.fabric.microsoft.com/{self.warehouse}/{self.folder}/{name}"

    def load(self):
        """(status, the metadata file the catalog serves)."""
        url = f"{self.endpoint}/v1/{self.warehouse}/namespaces/{self.schema}/tables/{self.tbl}"
        try:
            body, _ = self._http("GET", url)
        except urllib.error.HTTPError as e:
            return e.code, None
        return 200, json.loads(body)["metadata-location"].rsplit("/", 1)[-1]

    def names(self):
        workspace, lakehouse = self.warehouse.split("/", 1)
        query = {
            "resource": "filesystem",
            "recursive": "false",
            "directory": f"{lakehouse}/{self.folder}",
        }
        out = []
        while True:
            url = f"https://onelake.dfs.fabric.microsoft.com/{workspace}?{urllib.parse.urlencode(query)}"
            body, headers = self._http("GET", url)
            out += [p["name"].rsplit("/", 1)[-1] for p in json.loads(body)["paths"]]
            token = headers.get("x-ms-continuation")
            if not token:
                return out
            query["continuation"] = token

    def read(self, name):
        """(content, ETag)."""
        body, headers = self._http("GET", self._file("dfs", name))
        return body, headers["ETag"]

    def delete(self, name, etag):
        self._http("DELETE", self._file("dfs", name), {"If-Match": etag})

    def create(self, name, content):
        self._http(
            "PUT",
            self._file("blob", name),
            {"x-ms-blob-type": "BlockBlob", "If-None-Match": "*", "Content-Type": "application/json"},
            content,
        )


def newest_two(names):
    """The two highest metadata versions, newest first; refuses when their order is not clear."""
    found = sorted(((int(m[1]), n) for n in names if (m := VERSION.match(n))), reverse=True)
    if len(found) < 2:
        raise Refused("there is no earlier version to go back to")
    numbers = [v for v, _ in found[:3]]
    if len(set(numbers)) != len(numbers):
        raise Refused(f"several metadata files share a version number: {[n for _, n in found[:3]]}")
    return found[0][1], found[1][1]


def wait_for(store, name, tries, pause):
    for i in range(tries):
        if i:
            time.sleep(pause)
        status, served = store.load()
        print(f"  loadTable: {status} {served or ''}", flush=True)
        if status == 200 and served == name:
            return True
    return False


def repair(table, store, tries=6, pause=10):
    status, served = store.load()
    if status not in (400, 500):
        raise Refused(f"loadTable answers {status} ({served}), nothing to repair here")
    newest, previous = newest_two(store.names())
    content, etag = store.read(newest)
    if content:
        raise Refused(f"{newest} is not empty ({len(content):,} bytes)")
    good, _ = store.read(previous)
    try:
        meta = json.loads(good)
        location = meta["location"].rstrip("/")
        snapshot = meta["current-snapshot-id"]
    except (ValueError, KeyError, TypeError, AttributeError) as e:
        raise Refused(f"{previous} is not valid metadata: {e!r}") from None
    if not location.endswith("/Tables/" + table.replace(".", "/")):
        raise Refused(f"{previous} is of another table: {location}")

    print(f"{table}: back to {previous} (snapshot {snapshot}); removing {newest}", flush=True)
    store.delete(newest, etag)
    if wait_for(store, previous, tries, pause):
        return previous
    print(f"{table}: still not served; writing that version as {newest}", flush=True)
    store.create(newest, good)
    if wait_for(store, newest, tries, pause):
        return newest
    raise RuntimeError(f"{table} still cannot be loaded; {previous} is intact")


def main():
    name = os.environ.get("REPAIR_TABLE", "").strip()
    matches = [t for t in TABLES if t == name or t.split(".", 1)[1] == name]
    if len(matches) != 1:
        print(f"::error::'{name}' is not one of the maintained tables: {', '.join(TABLES)}")
        return 1
    try:
        served = repair(matches[0], Store(matches[0]))
    except Refused as e:
        print(f"::error::{matches[0]}: nothing changed: {e}")
        return 1
    except (RuntimeError, urllib.error.URLError) as e:
        print(f"::error::{matches[0]}: {e}")
        return 1
    print(f"{matches[0]}: readable again at {served}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
