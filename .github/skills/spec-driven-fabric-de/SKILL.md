---
name: spec-driven-fabric-de
description: Build and operate a spec-driven, full-stack analytical lakehouse on Microsoft Fabric using plain Python ingestion, test-first SQL + dbt (DuckDB, LakeSail, Polars, built-in Fabric Spark via Livy, or Fabric Warehouse), Direct Lake Parquet layout checks, one Apache Ossie semantic model, and zero-secret GitHub Actions OIDC deployments. Use when scaffolding, extending, or reviewing a Fabric data engineering repository or pipeline.
---

# Spec-Driven Full-Stack Data Engineering on Microsoft Fabric

Build and evolve batch analytical / BI lakehouses on Microsoft Fabric using open formats at every boundary (`Parquet` archive log → `Iceberg` / `Delta` tables → `Apache Ossie` semantic model) so compute engines and AI coding agents remain interchangeable.

Reference implementations:
- `djouallah/analytics-as-code` (this repo: Python ingestion, DuckDB/Sail/Polars/Velox/FabricSpark/DWH dbt setup, Direct Lake Parquet layout checks, Apache Ossie semantic model + Power BI & web parity)
- `djouallah/fabric-medallion-dbt` (built-in Fabric Spark over Livy + Fabric Warehouse via `dbt-fabric` + Variable Library + `dev`/`production` OIDC)
- `djouallah/direct-lake-parquet-layout` (measured Direct Lake Parquet layout rules on live Fabric capacity)

---

## Step 0: Human Spec Gate (Mandatory Before Writing Code)

Never invent business rules, target grain, or production workspace IDs. Before scaffolding or modifying pipelines, collect and confirm `spec.md` with the user:

1. **What I have:** Source feeds/files/APIs, format, cadence, volatility (do upstream files rotate or vanish?), and PII status (if PII is present, DEV must use masked, sampled, or synthetic data).
2. **What I want:** Target star schema (dimensions, facts, exact grain, and any daily/hourly pre-aggregates required by BI).
3. **Business rules:** Explicit domain invariants no LLM can infer (deduplication rules across differing IDs, sign/accounting identities, physical bounds, excluded test records, late-arriving data, cross-grain reconciliation rules).
4. **Target compute engine:**
   - `duckdb` — default for lean capacity (2-vCore Fabric Python notebook, Iceberg on OneLake)
   - `sail` or `polars` — single-node Rust engines on OneLake Iceberg
   - `fabricspark` — managed Fabric built-in Spark runtime over Livy (**never** install Spark/JVM/JARs locally; writes Delta)
   - `dwh` — Fabric Warehouse via Microsoft's official `dbt-fabric` T-SQL adapter
5. **Deployment topology & target workspace:** Solo developer (local Git + `az login` + `fabric/deploy.py` directly from laptop, no GitHub required) vs. Team/Production (PR checks + OIDC Service Principal CI/CD, never targeting PROD from a laptop), plus workspace & Lakehouse/Warehouse names.

Write or update `spec.md` and confirm it before generating code.

---

## Step 1: Decoupled, Engine-Neutral Python Ingestion

Raw ingestion from volatile sources is the single most important — and only truly irreversible — step in the workflow. Transformations are deterministic and cheap to rebuild; uncaptured volatile data is gone forever.

- Implement ingestion as a standalone Python step (`ingestion/ingest.py`) using plain libraries (`obstore`, `pyarrow`, etc.) with **no** transformation engine dependency.
- Keep ingestion and transformation strictly separate **even if the team uses DataFrame APIs (PySpark, Polars)** instead of SQL.
- Land raw source files **untouched** into durable OneLake `Files/` alongside a durable Parquet archive log (`Files/csv_archive_log.parquet`). Never interpolate, filter, or reshape in the source layer.
- Isolate per-feed failures: an unreachable upstream feed emits a `::warning::` and skips itself for that run instead of failing other feeds; failed OneLake writes **must** raise.
- Add fast offline unit tests (`ingestion/test_ingest.py`) for extraction, schema edge cases, and archive-log idempotency.
- *Production isolation:* When advising on production topology, recommend isolating raw ingestion in a dedicated **ingestion Lakehouse** (or separate Fabric workspace with read-only downstream access) so rebuilds and consumer permissions cannot touch the immutable raw archive.

---

## Step 2: Write Business-Rule Tests Before SQL (3-Layer Testing)

Do **not** write transformation SQL until tests exist and have been reviewed:

1. **Ingestion tests:** Offline unit tests (`python -m unittest discover -s ingestion -p "test_*.py" -v`).
2. **dbt schema + business-rule tests (`dbt/tests/`):**
   - Treat `unique` / `not_null` / `accepted_values` as a baseline only — they miss semantic bugs like duplicate business events with distinct transaction IDs.
   - Encode every rule from `spec.md` as a custom SQL assertion returning 0 rows: accounting identities, sign/scale bounds, deduplication invariants, freshness checks, and cross-grain reconciliations.
3. **Semantic-model & DAX measure tests (offline first via `dax-sql` + DuckDB):**
   - Compile and execute every `dialect: DAX` measure in `semantic_model/ossie.yaml` headlessly against local `ci.duckdb` right after `dbt build --target ci` — no Power BI Desktop or Fabric compute needed (note: running a local engine against a OneLake DEV Lakehouse still incurs OneLake storage transaction CUs):
     ```bash
     node semantic_model/scripts/test_ossie_measures.mjs --db ci.duckdb
     # Inspect generated SQL for one measure:
     node semantic_model/scripts/test_ossie_measures.mjs --db ci.duckdb --measure "Generation MWh" --show-sql
     ```
   - Cover core filter contexts (grand total, by dimension, empty filter, time boundaries), run zero-arithmetic UI lint (`front_end/parity/page_lint.mjs`), and keep live XMLA checks (`check_model.py`, `parity_model.py`) as the final oracle for VertiPaq quirks (case-insensitivity, fixed-decimal division, reserved DAX variable names).
4. **Adversarial review:** Never let the agent that writes SQL be the sole reviewer of its tests. Run an explicit adversarial pass comparing `spec.md` against `dbt/tests/` to find ways buggy SQL could pass all tests while violating a business rule.

---

## Step 3: Declarative SQL + dbt Transformations

- Use **SQL + dbt** for transformations:
  - Small execution blast radius (no network sockets, threads, or filesystem side effects).
  - Closed, readable vocabulary that humans can inspect and debug when tests fail (unlike open-ended Python DataFrame / helper abstractions).
  - Open table formats (`Iceberg` / `Delta`) and `dbt test` stay portable across engines; dialect-specific SQL stays cleanly isolated per target tree (`duckdb/`, `spark/`, `polars/`, `dwh/`).
- Enforce **scan/cost guardrails**: use watermark tables (`landing.processed_files`) and literal manifest/partition date bounds so large facts are never full-scanned on incremental runs.
- Validate locally first on a local engine (DuckDB, Polars, LakeSail, etc. — e.g. `dbt build --target ci --project-dir dbt --profiles-dir dbt`) before running against DEV OneLake.

---

## Step 4: Direct Lake Parquet Layout & Table Maintenance

Direct Lake transcodes **1 Parquet row group → 1 VertiPaq segment**. Enforce these measured rules on mart tables feeding Power BI:

- **Row groups:** Target **2M–6M rows per row group** for large facts (never tiny library defaults like DuckDB's 122,880 rows; avoid `< 8` groups on very large tables so warm multi-threaded scans do not starve).
- **Global sort:** Order fact writes by the primary query filter columns (row order survives transcoding and keeps paying on hot queries).
- **Dictionary encoding:** Keep dictionary encoding active and ensure Parquet footers declare `encoding_stats`.
- **Fabric Spark (`fabricspark`):** Set `spark.fabric.resourceProfile = readHeavyForPBI` (enables V-Order; 1.0×–2.3× less Direct Lake CU vs. default `writeHeavy`) and `DBT_FABRICSPARK_SKIP_OPTIMIZE=true`.
- **Audit & maintain:** Run `catalog/check_parquet_layout.py` (or `table_maintenance.yml` with `run_layout=true`) to verify row-group sizing, dictionary coverage, and V-Order markers. Schedule compaction + snapshot expiry (`catalog/maintain.py`), keeping snapshot retention longer than any outage window so Direct Lake's last-good framing is never vacuumed.

---

## Step 5: One Semantic Model in Apache Ossie (Test Locally, Then Publish)

- Author tables, keys, relationships, and DAX measures **once** in `semantic_model/ossie.yaml` (stay on `0.2.0.dev0` + `custom_extensions` while Fabric Semantic Views preview rejects `0.3.0.dev0`), and verify all measures locally via `test_ossie_measures.mjs` (Step 2) before publishing.
- **Default for CI / Service Principals, Warehouses, and full `POWER_BI` extensions (`--mode tmsl`):** compiles `ossie.yaml` → `model.bim` via `ossie_to_bim.mjs` and publishes via `fabric-cicd` (supports `--lakehouse`, `--warehouse`, `--refresh`, and `--dry-run <dir>`):
  ```bash
  python semantic_model/scripts/deploy_model.py \
    --mode tmsl \
    --ossie semantic_model/ossie.yaml \
    --workspace <ws-guid> \
    --lakehouse <lh-guid>
  ```
- **Preview option for interactive Pro/PPU users on standalone Lakehouses (`--mode semantic-view`):** uploads `ossie.yaml` (`0.2.0.dev0`) to `<lakehouse>/Context/Semantic Views/<view>/` and calls `POST /v1/workspaces/{ws}/lakehouses/{lh}/semanticViews/{view}/publish?beta=true` (zero Node / `model.bim` / `fabric-cicd`). Do **not** use for Service Principal CI/CD yet — preview currently rejects SPs with `HTTP 400: Free User cannot apply model changes` and ignores `custom_extensions`.

---

## Step 6: Deploy to Fabric (Solo Laptop vs. Team CI/CD) & Gate Refresh

Both paths run the exact same `fabric/deploy.py` (`fab deploy --config` + Fabric REST API):

- **Solo developer (local Git only — no GitHub required):**
  - Keep everything versioned in local Git, develop and test locally in VS Code, then authenticate with `az login` and publish directly from your laptop (`WS_ID=<ws-guid> python fabric/deploy.py data model schedule`).
- **Team / Production (PR gates + OIDC CI/CD):**
  - Humans only touch DEV locally (`az login` against a DEV workspace with masked/sample data if PII, or offline `--target ci`). Never deploy to PROD from a laptop.
  - PRs run offline ingestion tests, local dbt build/tests, and compiler/lint checks.
  - Deployments run exclusively via GitHub Actions (or Azure DevOps) + **OIDC federated credentials** (`azure/login@v2`, zero client secrets) using an Entra Service Principal, with `dev` and `production` environments and **Required reviewers** on `production`.
  - **Break-glass recovery:** Never patch PROD manually; recover from bad loads or schema changes via audited `workflow_dispatch` rebuilds (`DROP` + CTAS refill from the immutable raw archive).
- **Gate Power BI refresh on green tests (both solo and team):** Disable *"Keep your Direct Lake data up to date"* (or use Import) and refresh/reframe the semantic model only after all tables finish building and `dbt test` succeeds.

---

## Known Platform & Tooling Traps (Required Workarounds)

Full live-verified issue list: `doc/BUGS.md`. Apply these required workarounds:

| Area | Known Gap / Upstream Issue | Required Workaround |
|---|---|---|
| **Fabric OIDC** | Fabric Workspace Identities cannot federate OIDC with GitHub yet. | Use an Entra App Registration (Service Principal) with per-environment GitHub OIDC federated credentials. |
| **Fabric Python Notebooks** | No Fabric Environment support and no Azure CLI (`az`). | `pip install` pinned `dbt/requirements/<engine>.txt` per run; fetch tokens via `notebookutils.credentials.getToken(...)` in Fabric and `az login` locally. |
| **Managed Fabric Spark** | Never install Spark/JVM/JARs locally. `dbt-fabricspark` omits `dbt-spark`; `1.13.5` breaks profiles without `database`. | Use Fabric's built-in Spark runtime over Livy (`type: fabricspark`, `method: livy`), latest stable `dbt-fabricspark` + explicit `dbt-spark`, set `database` to the lakehouse name, `readHeavyForPBI` and `DBT_FABRICSPARK_SKIP_OPTIMIZE=true`. |
| **Fabric Warehouse (`dwh`)** | `dbt-fabric` uses pure-Python `mssql-python` (no ODBC), but Warehouse writes many smaller Parquet files (~2M-row row groups) with no custom sort/RG control. | Keep default V-Order enabled (`SET VORDER = OFF` is irreversible). |
| **`microsoft/fabric-cli` (`fab`)** | `#317`: no recursive upload (`fab cp -r`). `#316`: `fab job run-sch` twice creates duplicate enabled schedules. `#198`: missing `--wait`/`--json`. | Upload project trees via `azure-storage-file-datalake` (`fabric/deploy.py`); `PATCH` schedules via Fabric REST API. |
| **DuckDB Iceberg** | `duckdb/duckdb-iceberg#1606`: `write.parquet.row-groups-per-file` is a no-op. `#1842`: orphan removal does not delete on Azure/OneLake. | Size files via `write.target-file-size-bytes`; skip Azure orphan deletes in `maintain.py` until fixed upstream. |
| **Fabric Semantic Views API (preview)** | Rejects Service Principals (`HTTP 400: Free User`), pins Ossie to `0.2.0.dev0`, ignores `custom_extensions`, and blocks Warehouses & Git/pipeline/private-link workspaces. | Use `--mode tmsl` by default for CI/SPs, Warehouses, and `POWER_BI` extensions; reserve `--mode semantic-view` for interactive user publish on standalone Lakehouses (`0.2.0.dev0`). |
| **Power BI REST `executeQueries` SP Auth** | Returns HTTP 401 to Service Principals on Direct Lake SSO models. | Query DAX over XMLA (ADOMD.NET) in CI (`check_model.py`, `parity_model.py`). |
