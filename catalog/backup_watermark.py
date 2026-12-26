"""Preserve landing.processed_files under OneLake Files before a catalog recovery."""

import hashlib
import json
import os
import subprocess
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import unquote, urlparse

import fastavro
import obstore
from obstore.store import from_url


def inventory(store):
    return {obj["path"]: (obj["size"], obj["e_tag"]) for batch in obstore.list(store) for obj in batch}


def verify_snapshot(root):
    latest = max((root / "metadata").glob("*.metadata.json"), key=lambda p: int(p.name.split("-")[0]))
    md = json.loads(latest.read_bytes())
    snapshot = next(s for s in md["snapshots"] if s["snapshot-id"] == md["current-snapshot-id"])

    def local(uri):
        path = unquote(urlparse(uri).path).split("/Tables/landing/processed_files/", 1)[1]
        return root / path

    live = set()
    with local(snapshot["manifest-list"]).open("rb") as manifests:
        for manifest in fastavro.reader(manifests):
            with local(manifest["manifest_path"]).open("rb") as entries:
                for entry in fastavro.reader(entries):
                    if entry["status"] == 2:
                        continue
                    data = entry["data_file"]
                    file = local(data["file_path"])
                    if file.stat().st_size != data["file_size_in_bytes"]:
                        raise ValueError(f"Wrong size: {file.name}")
                    if not data.get("content"):
                        live.add(file)
    if not live or len(live) != int(snapshot["summary"]["total-data-files"]):
        raise ValueError("Snapshot file count mismatch")
    print(f"{latest.name}: {len(live)} live data files, {len(md['metadata-log'])} prior versions")


def main():
    lake = os.environ["LAKEHOUSE"]
    token = os.environ["ONELAKE_TOKEN"]
    source = from_url(lake + "/Tables/landing/processed_files", bearer_token=token)
    dest = from_url(lake + "/Files", bearer_token=token)
    key = f"recovery/processed_files/{os.environ['GITHUB_RUN_ID']}-{os.environ['GITHUB_RUN_ATTEMPT']}.tar.zst"
    before = inventory(source)
    print(f"Copying {len(before)} files, {sum(size for size, _ in before.values())} bytes", flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "processed_files"
        archive = Path(tmp) / "backup.tar.zst"

        def download(path):
            file = root / path
            if not file.resolve().is_relative_to(root):
                raise ValueError("Invalid source path")
            file.parent.mkdir(parents=True, exist_ok=True)
            if file.write_bytes(bytes(obstore.get(source, path).bytes())) != before[path][0]:
                raise ValueError(f"Incomplete download: {path}")

        with ThreadPoolExecutor(12) as pool:
            for count, _ in enumerate(pool.map(download, before), 1):
                if count % 500 == 0:
                    print(f"Downloaded {count} files", flush=True)
        verify_snapshot(root)
        subprocess.run(["tar", "--zstd", "-cf", archive, "-C", tmp, root.name], check=True)
        with archive.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        obstore.put(dest, key, archive.read_bytes())
        saved = bytes(obstore.get(dest, key).bytes())
        if hashlib.sha256(saved).hexdigest() != digest:
            raise ValueError("Backup readback mismatch")
        if inventory(source) != before:
            raise ValueError("Source changed during backup")
        print(f"Verified Files/{key}: {len(saved)} bytes, SHA256 {digest}")


if __name__ == "__main__":
    main()
