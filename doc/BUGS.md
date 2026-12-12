# Identified Platform, CLI & Ecosystem Bugs / Gaps

Live-verified limitations encountered while building and running `analytics-as-code` on Microsoft Fabric.

## A. Microsoft Fabric Platform Gaps
- **No OIDC federation between Fabric Workspace Identity and GitHub (biggest CI/CD pain point in Fabric today):** Teams still have to request central-IT Entra App Registrations instead of federating a Workspace Identity directly with GitHub OIDC.
- **Python notebooks lack Fabric Environment support:** Must `pip install` pinned packages every run.
- **Python notebooks lack Azure CLI (`az`) support:** Forces branching between `notebookutils.credentials.getToken(...)` in Fabric and `az login` locally.
- **Fabric Warehouse (`dwh`) Parquet layout:** V-Order is on by default, but Warehouse writes many smaller files (~2M-row row groups) with no custom sort or row-group control for Direct Lake.
- **Fabric Semantic Views preview constraints (`POST .../semanticViews/{view}/publish?beta=true`):**
  - **Service Principal rejected as Free User (live-reproduced 2026-12-12 on `power`):** Calling `publish?beta=true` as an Entra Service Principal compiles `0.2.0.dev0` cleanly, then fails with `HTTP 400: Free User cannot apply model changes, upgrade to PowerBI Pro` (SPs have no user Pro license; `--mode tmsl` via `fabric-cicd` works with the exact same SP).
  - **Version pinned to `0.2.0.dev0`:** Rejects Ossie `0.3.0.dev0` with `OSSIE_VERSION_MISMATCH`.
  - **Extensions & workspace limits:** Ignores `custom_extensions` (no `bothDirections`, `formatString`, `isHidden`), targets Lakehouses only, and blocks workspaces connected to Git, deployment pipelines, Power Platform solutions, or private links.
- **Service Principal blocked on Power BI REST `executeQueries`:** Power BI REST `executeQueries` returns 401 to Service Principals on Direct Lake SSO models (forcing XMLA / ADOMD.NET in CI for automated DAX checks).

## B. `microsoft/fabric-cli` (`fab`) Gaps
- `microsoft/fabric-cli#317` — No recursive local upload / `fab sync` (`fab cp -r` unsupported).
- `microsoft/fabric-cli#316` — Running `fab job run-sch` twice creates duplicate enabled schedules.
- `microsoft/fabric-cli#198` — CI/CD ergonomics (`--wait`, `--json`, workspace GUID support).

## C. Open-Format, Adapter & Engine Ecosystem Gaps
- **Apache Ossie (`0.2.0.dev0` vs `0.3.0.dev0`):** Power BI–specific properties (`bothDirections`, `formatString`, `isHidden`, Direct Lake partitions) still rely on `POWER_BI` extensions and DAX measures. This repo stays on `0.2.0.dev0` (`custom_extensions`) because Fabric Semantic Views preview rejects `0.3.0.dev0` (`nonportable_extensions`).
- **DuckDB Iceberg:** `duckdb/duckdb-iceberg#1606` (`write.parquet.row-groups-per-file` is a no-op; size-only rotation); `duckdb/duckdb-iceberg#1842` (orphan file removal not yet supported on Azure/OneLake).
- **`dbt-fabricspark`:** Does not declare `dbt-spark` as a dependency; `1.13.5` breaks profiles omitting `database` (pin `1.13.4`); runs `OPTIMIZE` automatically unless `DBT_FABRICSPARK_SKIP_OPTIMIZE=true`.
- **Polars / dbt v2 Fusion:** `dbt-labs/dbt#17509`, `datamindedbe/dbt-polars#82`, `pola-rs/polars#31599`.
