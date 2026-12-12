"""Publish an Apache Ossie semantic model (`ossie.yaml`) to a Microsoft Fabric workspace as a
Power BI Direct Lake SemanticModel item.

Two publish modes:

  1. TMSL via `fabric-cicd` (`--mode tmsl`, default):
     Converts Ossie YAML -> `model.bim` via `semantic_model/scripts/ossie_to_bim.mjs` and
     publishes via `fabric-cicd`. Works with Service Principals, Lakehouses, Warehouses,
     and full `POWER_BI` extensions (`bothDirections`, `formatString`, `isHidden`).

  2. Native Fabric Semantic Views REST API (`--mode semantic-view`, Lakehouse preview):
     Uploads the Ossie YAML (`0.2.0.dev0`) to `<lakehouse>/Context/Semantic Views/<view>/` and calls
       POST https://api.fabric.microsoft.com/v1/workspaces/{ws}/lakehouses/{lh}/semanticViews/{view}/publish?beta=true
     Fabric validates the YAML against the lakehouse and publishes a read-only Direct Lake
     semantic model — zero Node, zero `model.bim`, zero `fabric-cicd`.
     (Preview constraints: rejects Service Principals with HTTP 400 Free User, pins Ossie to
     `0.2.0.dev0`, ignores `custom_extensions`, targets standalone Lakehouses only, and blocks
     workspaces with Git, deployment pipelines, Power Platform solutions, or private links.)

Examples:
    # Native Fabric Semantic Views REST API (no Node / no model.bim / no fabric-cicd):
    python semantic_model/scripts/deploy_model.py \\
        --mode semantic-view \\
        --ossie semantic_model/ossie.yaml \\
        --workspace <workspace-guid> --lakehouse <lakehouse-guid>

    # TMSL via fabric-cicd (Lakehouse or Warehouse):
    python semantic_model/scripts/deploy_model.py \\
        --mode tmsl --ossie semantic_model/ossie.yaml \\
        --workspace <workspace-guid> --warehouse <warehouse-guid> [--refresh] [--dry-run ./out]
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

import yaml  # PyYAML

REPO = Path(__file__).resolve().parents[2]
DEFAULT_OSSIE = REPO / "semantic_model" / "ossie.yaml"
# Fixed logicalId for this repo's `nem` model so fabric-cicd updates the existing item in place.
DEFAULT_NEM_LOGICAL_ID = "d0f250b0-e001-44ac-91d8-48faea5ec2ed"
FABRIC_API = "https://api.fabric.microsoft.com/v1"
PBI_API = "https://api.powerbi.com/v1.0/myorg"


def diagnostic_line(d: dict) -> str:
    """Format one Fabric Semantic View diagnostic with file/line/semanticPath."""
    src = d.get("source") or {}
    at = ""
    if src.get("path"):
        parts = [src["path"]]
        if (src.get("start") or {}).get("line"):
            parts.append(f"line {src['start']['line']}")
        if src.get("semanticPath"):
            parts.append(src["semanticPath"])
        at = f"({', '.join(parts)})"
    args_str = json.dumps(d["messageArguments"]) if d.get("messageArguments") else ""
    return " ".join(p for p in (d.get("severity"), d.get("code"), d.get("message"), at, args_str) if p)


def _extract_diagnostics(body: dict | str | None) -> list[str]:
    if not isinstance(body, dict):
        return []
    out: list[str] = []
    for m in body.get("moreDetails") or []:
        msg = m.get("message") if isinstance(m, dict) else None
        if not msg:
            continue
        try:
            parsed = json.loads(msg)
            diags = parsed.get("diagnostics") if isinstance(parsed, dict) else None
            if diags:
                out.extend(diagnostic_line(d) for d in diags)
                continue
        except (ValueError, TypeError):
            pass
        out.append(str(msg))
    return out


def upload_semantic_view_yaml(workspace: str, lakehouse: str, view_name: str, ossie_path: Path) -> str:
    """Upload Ossie YAML into OneLake `<lakehouse>/Context/Semantic Views/<view_name>/<filename>`."""
    from azure.identity import AzureCliCredential
    from azure.storage.filedatalake import DataLakeServiceClient

    remote_path = f"{lakehouse}/Context/Semantic Views/{view_name}/{ossie_path.name}"
    client = DataLakeServiceClient(
        "https://onelake.dfs.fabric.microsoft.com",
        credential=AzureCliCredential(),
    ).get_file_system_client(workspace)
    client.get_file_client(remote_path).upload_data(ossie_path.read_bytes(), overwrite=True)
    print(f"uploaded {ossie_path.name} -> {remote_path}")
    return remote_path


def publish_semantic_view(
    workspace: str,
    lakehouse: str,
    view_name: str,
    token: str | None = None,
    api_base: str = FABRIC_API,
    poll_interval_s: float = 3.0,
    max_polls: int = 100,
    http_request=None,
) -> dict:
    """Call Fabric's native Semantic Views publish REST API (`?beta=true`).

    Handles synchronous 200 responses, 202 long-running operations, and structured compiler
    diagnostics from `moreDetails`. Returns `{"model_id": ..., "warnings": [...]}`.
    """
    if not token:
        token = os.environ.get("FABRIC_TOKEN")
    if not token:
        from azure.identity import AzureCliCredential
        token = AzureCliCredential().get_token("https://api.fabric.microsoft.com/.default").token

    def default_request(method: str, url: str) -> tuple[int, dict, str]:
        headers = {"Authorization": f"Bearer {token}"}
        if method == "POST":
            headers["Content-Length"] = "0"
        req = urllib.request.Request(url, method=method, data=b"" if method == "POST" else None, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=300) as r:
                hdrs = {k.lower(): v for k, v in r.headers.items()}
                return r.status, hdrs, r.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as e:
            hdrs = {k.lower(): v for k, v in e.headers.items()}
            return e.code, hdrs, e.read().decode("utf-8", errors="replace")

    send = http_request or default_request
    url = (
        f"{api_base}/workspaces/{workspace}/lakehouses/{lakehouse}"
        f"/semanticViews/{urllib.parse.quote(view_name, safe='')}/publish?beta=true"
    )
    status, headers, raw = send("POST", url)
    try:
        body = json.loads(raw) if raw else {}
    except ValueError:
        body = raw

    if status == 202:
        op_url = headers.get("location")
        if not op_url and headers.get("x-ms-operation-id"):
            op_url = f"{api_base}/operations/{headers['x-ms-operation-id']}"
        if not op_url:
            raise RuntimeError(f"Fabric returned 202 publishing {view_name} with no Location or x-ms-operation-id")
        for _ in range(max_polls):
            wait_s = float(headers.get("retry-after") or poll_interval_s)
            if wait_s > 0:
                time.sleep(wait_s)
            p_status, headers, p_raw = send("GET", op_url)
            p_body = json.loads(p_raw) if p_raw else {}
            if p_status >= 400:
                raise RuntimeError(f"Polling publish of {view_name} failed (HTTP {p_status}): {p_raw[:500]}")
            state = p_body.get("status")
            if state == "Succeeded":
                return {"model_id": None, "warnings": []}
            if state in ("Failed", "Cancelled"):
                err = p_body.get("error") or p_body
                diags = _extract_diagnostics(err if isinstance(err, dict) else {})
                why = "\n".join(diags) if diags else json.dumps(err)
                raise RuntimeError(f"Fabric did not publish {view_name} ({state}): {why}")
        raise RuntimeError(f"Timed out waiting for Fabric to publish semantic view {view_name}")

    if not (200 <= status < 300):
        diags = _extract_diagnostics(body)
        if isinstance(body, dict) and body.get("errorCode") == "DuplicateDatasetNamesInWorkspace":
            why = (
                f"workspace {workspace} has more than one semantic model named {view_name}; "
                f"delete duplicates and keep the one named in SystemContext/Semantic Views/{view_name}/metadata.json"
            )
        elif diags:
            why = "\n".join(diags)
        elif isinstance(body, dict):
            why = body.get("message") or body.get("errorCode") or f"HTTP {status}"
        else:
            why = str(body) or f"HTTP {status}"
        raise RuntimeError(f"Fabric did not publish {view_name} (HTTP {status}): {why}")

    model_id = ((body.get("semanticModel") or {}).get("id")) if isinstance(body, dict) else None
    raw_warnings = (body.get("warnings") or []) if isinstance(body, dict) else []
    warnings = [w if isinstance(w, str) else diagnostic_line(w) for w in raw_warnings]
    return {"model_id": model_id, "warnings": warnings}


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
    parser.add_argument(
        "--mode",
        choices=("semantic-view", "tmsl"),
        default=os.environ.get("PUBLISH_MODE", "tmsl"),
        help="semantic-view: native Fabric Semantic Views REST API (no Node/model.bim); tmsl: ossie_to_bim + fabric-cicd",
    )
    parser.add_argument("--ossie", default=str(DEFAULT_OSSIE), help="Path to Ossie YAML file")
    parser.add_argument("--workspace", default=os.environ.get("WS_ID"), help="Fabric workspace GUID (default: $WS_ID)")
    parser.add_argument("--lakehouse", default=os.environ.get("LH_ID"), help="Fabric lakehouse GUID (default: $LH_ID)")
    parser.add_argument("--warehouse", default=os.environ.get("WH_ID"), help="Fabric warehouse GUID (Direct Lake on Warehouse; overrides --lakehouse)")
    parser.add_argument("--name", default=None, help="Override displayName / semantic view folder name (default: ossie.yaml name)")
    parser.add_argument("--logical-id", default=None, help="Override Fabric item logicalId (tmsl mode)")
    parser.add_argument("--skip-upload", action="store_true", help="semantic-view mode: call publish without re-uploading YAML")
    parser.add_argument("--refresh", action="store_true", help="Refresh the semantic model after publishing")
    parser.add_argument("--dry-run", metavar="DIR", help="tmsl mode: write generated Fabric item into DIR without publishing")
    args = parser.parse_args([] if argv is None and __name__ != "__main__" else argv)

    ossie_path = Path(args.ossie).resolve()
    workspace = args.workspace
    target_item_id = args.warehouse or args.lakehouse
    if not workspace or not target_item_id:
        raise SystemExit("Both --workspace (or WS_ID) and --lakehouse/--warehouse (or LH_ID/WH_ID) are required")

    if args.mode == "semantic-view":
        if args.warehouse:
            raise SystemExit("--mode semantic-view targets a Lakehouse (--lakehouse); use --mode tmsl for a Warehouse")
        doc = yaml.safe_load(ossie_path.read_text(encoding="utf-8"))
        view_name = args.name or doc["name"]
        if not args.skip_upload:
            upload_semantic_view_yaml(workspace, target_item_id, view_name, ossie_path)
        result = publish_semantic_view(workspace, target_item_id, view_name)
        print(f"published Semantic View {view_name!r} -> model_id={result['model_id']}")
        for w in result["warnings"]:
            print(f"::warning::{w}")
        if args.refresh:
            refresh_model(workspace, view_name)
        return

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
