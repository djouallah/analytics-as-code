"""Publish an Apache Ossie semantic model (`ossie.yaml`) to a Microsoft Fabric workspace as a
Power BI Direct Lake SemanticModel item.

    # Default (reads semantic_model/ossie.yaml, WS_ID, LH_ID or WH_ID from env):
    python semantic_model/scripts/deploy_model.py

    # Standalone CLI for any Ossie YAML targeting a Fabric Lakehouse or Warehouse:
    python semantic_model/scripts/deploy_model.py \\
        --ossie path/to/model.yaml \\
        --workspace <workspace-guid> \\
        --lakehouse <lakehouse-guid> \\   # or --warehouse <warehouse-guid>
        [--name custom_name] [--refresh] [--dry-run ./out_item]

How it works:
  1. Converts the Ossie YAML to TMSL (`model.bim`) via `semantic_model/scripts/ossie_to_bim.mjs`
     (dax-sql/formats/ossie.js).
  2. Writes a valid Fabric SemanticModel item folder (`.platform`, `definition.pbism`, `model.bim`)
     with `{WS_ID}` and `{LH_ID}` substituted for the target workspace and Lakehouse/Warehouse
     (Direct Lake on OneLake uses the exact same OneLake URL pattern for both).
  3. Publishes the item via `fabric-cicd` (or writes it to `--dry-run <dir>` without calling Fabric).
  4. Optionally triggers and waits for a Power BI REST refresh (`--refresh`).

Needs `az login` (azure/login on CI) as an identity that can create items in the workspace,
and node with `npm ci` at repo root (`yaml`, `dax-sql`) for `ossie_to_bim.mjs`.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import tempfile
import time
import urllib.request
import uuid
from pathlib import Path

import yaml  # fabric-cicd / PyYAML

REPO = Path(__file__).resolve().parents[2]
DEFAULT_OSSIE = REPO / "semantic_model" / "ossie.yaml"
# Fixed logicalId for this repo's `nem` model so fabric-cicd updates the existing item in place.
DEFAULT_NEM_LOGICAL_ID = "d0f250b0-e001-44ac-91d8-48faea5ec2ed"
PBI_API = "https://api.powerbi.com/v1.0/myorg"


def build_platform(display_name: str, logical_id: str) -> dict:
    return {
        "$schema": "https://developer.microsoft.com/json-schemas/fabric/gitIntegration/platformProperties/2.0.0/schema.json",
        "metadata": {"type": "SemanticModel", "displayName": display_name},
        "config": {"version": "2.0", "logicalId": logical_id},
    }


def write_item(
    out_dir: Path,
    ossie_path: Path,
    workspace: str,
    target_item_id: str,
    display_name: str | None = None,
    logical_id: str | None = None,
) -> tuple[str, Path]:
    """Generate `.platform`, `definition.pbism`, and `model.bim` under `out_dir/semantic_model`."""
    doc = yaml.safe_load(ossie_path.read_text(encoding="utf-8"))
    name = display_name or doc["name"]
    lid = logical_id or (
        DEFAULT_NEM_LOGICAL_ID
        if name == "nem" and ossie_path.resolve() == DEFAULT_OSSIE.resolve()
        else str(uuid.uuid5(uuid.NAMESPACE_DNS, f"ossie.semanticmodel.{name}"))
    )

    item_dir = out_dir / "semantic_model"
    item_dir.mkdir(parents=True, exist_ok=True)
    (item_dir / ".platform").write_text(
        json.dumps(build_platform(name, lid), indent=2), encoding="utf-8"
    )
    (item_dir / "definition.pbism").write_text(
        json.dumps({"version": "1.0"}), encoding="utf-8"
    )
    bim = item_dir / "model.bim"
    subprocess.run(
        ["node", str(REPO / "semantic_model" / "scripts" / "ossie_to_bim.mjs"), str(bim), str(ossie_path)],
        check=True,
    )
    bim_text = (
        bim.read_text(encoding="utf-8")
        .replace("{WS_ID}", workspace)
        .replace("{LH_ID}", target_item_id)
        .replace("{WH_ID}", target_item_id)
    )
    bim.write_text(bim_text, encoding="utf-8")
    return name, item_dir


def refresh_model(workspace: str, display_name: str, timeout_s: int = 300) -> None:
    """Trigger a Power BI REST refresh on the published semantic model and wait for completion."""
    token = os.environ.get("POWERBI_TOKEN")
    if not token:
        from azure.identity import AzureCliCredential
        token = AzureCliCredential().get_token("https://analysis.windows.net/powerbi/api/.default").token

    def call(method: str, path: str, body: dict | None = None):
        req = urllib.request.Request(
            f"{PBI_API}{path}",
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=120) as r:
            raw = r.read()
            return json.loads(raw) if raw else None

    datasets = call("GET", f"/groups/{workspace}/datasets")["value"]
    ds = next((d for d in datasets if d["name"] == display_name), None)
    if not ds:
        raise SystemExit(f"Semantic model {display_name!r} not found in workspace {workspace} for refresh")
    ds_id = ds["id"]
    call("POST", f"/groups/{workspace}/datasets/{ds_id}/refreshes", {"type": "full"})
    print(f"refresh started for {display_name} ({ds_id})")
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        time.sleep(5)
        latest = call("GET", f"/groups/{workspace}/datasets/{ds_id}/refreshes?$top=1")["value"][0]
        status = latest.get("status")
        if status == "Completed":
            print(f"refresh completed for {display_name}")
            return
        if status in ("Failed", "Disabled", "Cancelled"):
            raise SystemExit(f"refresh {status} for {display_name}: {latest.get('serviceExceptionJson')}")
    raise SystemExit(f"refresh timed out after {timeout_s}s for {display_name}")


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(
        description="Publish an Apache Ossie semantic model (ossie.yaml) to Microsoft Fabric."
    )
    parser.add_argument("--ossie", default=str(DEFAULT_OSSIE), help="Path to Ossie YAML file")
    parser.add_argument("--workspace", default=os.environ.get("WS_ID"), help="Fabric workspace GUID (default: $WS_ID)")
    parser.add_argument("--lakehouse", default=os.environ.get("LH_ID"), help="Fabric lakehouse GUID (default: $LH_ID)")
    parser.add_argument("--warehouse", default=os.environ.get("WH_ID"), help="Fabric warehouse GUID (Direct Lake on Warehouse; overrides --lakehouse)")
    parser.add_argument("--name", default=None, help="Override displayName (default: ossie.yaml name)")
    parser.add_argument("--logical-id", default=None, help="Override Fabric item logicalId")
    parser.add_argument("--refresh", action="store_true", help="Refresh the semantic model after publishing")
    parser.add_argument("--dry-run", metavar="DIR", help="Write generated Fabric item into DIR without publishing")
    args = parser.parse_args([] if argv is None and __name__ != "__main__" else argv)

    ossie_path = Path(args.ossie).resolve()
    workspace = args.workspace
    target_item_id = args.warehouse or args.lakehouse
    if not workspace or not target_item_id:
        raise SystemExit("Both --workspace (or WS_ID) and --lakehouse/--warehouse (or LH_ID/WH_ID) are required")

    if args.dry_run:
        out_dir = Path(args.dry_run).resolve()
        name, item_dir = write_item(out_dir, ossie_path, workspace, target_item_id, args.name, args.logical_id)
        print(f"dry-run: wrote SemanticModel {name!r} to {item_dir}")
        return

    from azure.identity import AzureCliCredential
    from fabric_cicd import FabricWorkspace, publish_all_items

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp).resolve()
        name, _ = write_item(tmp_path, ossie_path, workspace, target_item_id, args.name, args.logical_id)
        publish_all_items(FabricWorkspace(
            workspace_id=workspace,
            repository_directory=str(tmp_path),
            item_type_in_scope=["SemanticModel"],
            token_credential=AzureCliCredential(),
        ))
        print(f"published SemanticModel {name!r} -> workspace {workspace} (target item {target_item_id})")

    if args.refresh:
        refresh_model(workspace, name)


if __name__ == "__main__":
    main()
