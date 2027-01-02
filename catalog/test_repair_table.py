"""Offline unit tests for catalog/repair_table.py (no OneLake required)."""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import repair_table as rt

TABLE = "landing.fct_scada"
GOOD = json.dumps({"location": "abfss://w@h/l/Tables/landing/fct_scada", "current-snapshot-id": 1}).encode()
# 99999 -> 100000: the order is by number, not by text.
OLD, NEW = "99999-a.metadata.json", "100000-b.metadata.json"


class FakeStore:
    """Serves the newest metadata file; an empty one is a 400. `stuck` ignores removals."""

    def __init__(self, files, status=None, stuck=False):
        self.files, self.status, self.stuck = dict(files), status, stuck
        self.before, self.created = dict(files), []

    def load(self):
        if self.status:
            return self.status, None
        newest = max(self.files, key=lambda n: int(n.split("-")[0]))
        if not self.files[newest] or (self.stuck and not self.created):
            return 400, None
        return 200, newest

    def names(self):
        return [*self.files, "snap-1.avro"]

    def read(self, name):
        return self.files[name], "etag"

    def delete(self, name, etag):
        assert etag == "etag"
        del self.files[name]

    def create(self, name, content):
        self.created.append(name)
        self.files[name] = content


class RepairTableTests(unittest.TestCase):
    def test_removes_the_empty_newest_version(self) -> None:
        store = FakeStore({OLD: GOOD, NEW: b""})
        self.assertEqual(rt.repair(TABLE, store, tries=1), OLD)
        self.assertEqual(store.files, {OLD: GOOD})

    def test_writes_the_previous_version_when_removal_is_not_enough(self) -> None:
        store = FakeStore({OLD: GOOD, NEW: b""}, stuck=True)
        self.assertEqual(rt.repair(TABLE, store, tries=1), NEW)
        self.assertEqual(store.files, {OLD: GOOD, NEW: GOOD})

    def test_changes_nothing_when_a_condition_does_not_hold(self) -> None:
        other = GOOD.replace(b"fct_scada", b"fct_price")
        cases = {
            "table loads": FakeStore({OLD: GOOD, NEW: GOOD}),
            "token refused": FakeStore({OLD: GOOD, NEW: b""}, status=401),
            "newest not empty": FakeStore({OLD: GOOD, NEW: GOOD}, status=400),
            "previous empty too": FakeStore({OLD: b"", NEW: b""}),
            "previous of another table": FakeStore({OLD: other, NEW: b""}),
            "no previous": FakeStore({NEW: b""}),
            "two newest": FakeStore({OLD: GOOD, NEW: b"", "100000-c.metadata.json": b""}),
        }
        for label, store in cases.items():
            with self.subTest(label):
                with self.assertRaises(rt.Refused):
                    rt.repair(TABLE, store, tries=1)
                self.assertEqual(store.files, store.before)


if __name__ == "__main__":
    unittest.main()
