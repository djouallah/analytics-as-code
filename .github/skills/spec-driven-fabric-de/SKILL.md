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
5. **DEV workspace & target Lakehouse/Warehouse names** (never target PROD from a local machine).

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
   - Unlike static PBIP/TMDL linters (structure only) or Windows Power BI Desktop / live Fabric tests, **`dax-sql` lets you compile and execute `dialect: DAX` measures from `ossie.yaml` headlessly on local DuckDB** (`ci.duckdb` right after `dbt build --target ci`, or fixtures) with zero Fabric CU.
   - Test every measure across filter contexts (**alone / grand total**, **by dimension**, **blanks / empty selection**, **first & last period** for time intelligence), inspect the compiled SQL when debugging unexpected numbers, and assert key measures against independent reference SQL (`front_end/parity/repo.test.mjs`).
   - Run zero-arithmetic UI lint (`front_end/parity/page_lint.mjs`) and use live Fabric Semantic Views compiler diagnostics + XMLA (`check_model.py`, `parity_model.py`) as the final oracle for VertiPaq-specific quirks (case-insensitivity, fixed-decimal division, reserved DAX variable names).
4. **Adversarial review:** Never let the agent that writes SQL be the sole reviewer of its tests. Run an explicit adversarial pass comparing `spec.md` against `dbt/tests/` to find ways buggy SQL could pass all tests while violating a business rule.

---

## Step 3: Declarative SQL + dbt Transformations

- Use **SQL + dbt** for transformations:
  - Small execution blast radius (no network sockets, threads, or filesystem side effects).
  - Closed, readable vocabulary that humans can inspect and debug when tests fail (unlike open-ended Python DataFrame / helper abstractions).
  - Open table formats (`Iceberg` / `Delta`) and `dbt test` stay portable across engines; dialect-specific SQL stays cleanly isolated per target tree (`duckdb/`, `spark/`, `polars/`, `dwh/`).
- Enforce **scan/cost guardrails**: use watermark tables (`landing.processed_files`) and literal manifest/partition date bounds so large facts are never full-scanned on incremental runs.
- Validate locally first on offline DuckDB (`dbt build --target ci --project-dir dbt --profiles-dir dbt`) before running against DEV OneLake.

---

## Step 4: Direct Lake Parquet Layout & Table Maintenance

Direct Lake transcodes **1 Parquet row group → 1 VertiPaq segment**. Enforce these measured rules on mart tables feeding Power BI:

- **Row groups:** Target **2M–6M rows per row group** for large facts (never tiny library defaults like DuckDB's 122,880 rows; avoid `< 8` groups on very large tables so warm multi-threaded scans do not starve).
- **Global sort:** Order fact writes by the primary query filter columns (row order survives transcoding and keeps paying on hot queries).
- **Dictionary encoding:** Keep dictionary encoding active and ensure Parquet footers declare `encoding_stats`.
- **Fabric Spark (`fabricspark`):** Set `spark.fabric.resourceProfile = readHeavyForPBI` (enables V-Order; 1.0×–2.3× less Direct Lake CU vs. default `writeHeavy`) and `DBT_FABRICSPARK_SKIP_OPTIMIZE=true`.
- **Audit & maintain:** Run `catalog/check_parquet_layout.py` (or `table_maintenance.yml` with `run_layout=true`) to verify row-group sizing, dictionary coverage, and V-Order markers. Schedule compaction + snapshot expiry (`catalog/maintain.py`), keeping snapshot retention longer than any outage window so Direct Lake's last-good framing is never vacuumed.

---

## Step 5: One Semantic Model in Apache Ossie (Test Locally with `dax-sql`, Then Publish)

- Define tables, keys, relationships, and measures **once** in `semantic_model/ossie.yaml`.
- **Debug & verify measures locally before publishing:** Compile and run every DAX measure against local DuckDB via `dax-sql` (`node --test front_end/parity/repo.test.mjs`, or directly against `ci.duckdb`) to inspect generated SQL and catch filter-context, total, blank-row, and grain-switch bugs in seconds without touching Fabric capacity.
- **Preferred publish (Lakehouse): Fabric's native Semantic Views REST API** (`--mode semantic-view`) — uploads `ossie.yaml` to `<lakehouse>/Context/Semantic Views/<view>/` and calls `POST /v1/workspaces/{ws}/lakehouses/{lh}/semanticViews/{view}/publish?beta=true` (zero Node, zero `model.bim`, zero `fabric-cicd`):
  ```bash
  python semantic_model/scripts/deploy_model.py \
    --mode semantic-view \
    --ossie semantic_model/ossie.yaml \
    --workspace <ws-guid> \
    --lakehouse <lh-guid>
  ```
- **Fallback (Warehouse, or Git-connected / private-link workspaces during preview):** `--mode tmsl` compiles `ossie.yaml` → `model.bim` via `ossie_to_bim.mjs` and publishes via `fabric-cicd` (supports `--warehouse <wh-guid>`, `--refresh`, and `--dry-run <dir>`).

---

## Step 6: Dev / Prod Security Boundary, OIDC CI/CD & Gated Refresh

- **Humans only touch DEV:** Develop locally in VS Code on a branch using `az login` against a DEV workspace (masked/sample data if PII) or offline `--target ci`. Never deploy to PROD from a laptop.
- **100% automated tests and PROD via OIDC:**
  - PRs run offline ingestion tests, `dbt build --target ci`, and compiler/lint checks.
  - Deployments run exclusively via GitHub Actions + **OIDC federated credentials** (`azure/login@v2`, zero client secrets) using an Entra Service Principal, with GitHub `dev` and `production` Environments and **Required reviewers** on `production`.
- **Break-glass recovery:** Never patch PROD manually; recover from bad loads or schema changes via audited `workflow_dispatch` rebuilds (`DROP` + CTAS refill from the immutable raw archive).
- **Gate Power BI refresh on green tests:** Lakehouses have no multi-table transactions and dbt commits model by model. Disable *"Keep your Direct Lake data up to date"* (or use Import) and trigger semantic model refresh **only** when `dbt build` / `dbt test` succeeds.

---

## Known Platform & Tooling Traps (Required Workarounds)

| Area | Known Gap / Upstream Issue | Required Workaround |
|---|---|---|
| **Fabric OIDC** | Fabric Workspace Identities cannot federate OIDC with GitHub yet (biggest CI/CD pain point in Fabric). | Use an Entra App Registration (Service Principal) with per-environment GitHub OIDC federated credentials. |
| **Fabric Python Notebooks** | No Fabric Environment support and no Azure CLI (`az`) inside Python notebooks. | `pip install` pinned `dbt/requirements/<engine>.txt` per run; fetch tokens via `notebookutils.credentials.getToken(...)` in Fabric and `az login` locally. |
| **Managed Fabric Spark** | Never install Spark/JVM/JARs locally to target Fabric Spark. `dbt-fabricspark` omits `dbt-spark` from dependencies; `1.13.5` breaks profiles without `database`. | Use Fabric's built-in Spark runtime over Livy (`type: fabricspark`, `method: livy`), pin `dbt-fabricspark==1.13.4` + explicit `dbt-spark`, set `readHeavyForPBI` and `DBT_FABRICSPARK_SKIP_OPTIMIZE=true`. |
| **Fabric Warehouse (`dwh`)** | Official `dbt-fabric` uses pure-Python `mssql-python` (no ODBC needed), but Warehouse writes many smaller Parquet files (~2M-row row groups) with no custom sort/RG control. | Keep default V-Order enabled (`ALTER DATABASE ... SET VORDER = OFF` is irreversible) and document the Direct Lake layout trade-off. |
| **`microsoft/fabric-cli` (`fab`)** | `#317`: `fab cp -r` fails on local dirs (no `fab sync`). `#316`: `fab job run-sch` twice creates duplicate enabled schedules. `#198`: missing `--wait`/`--json`. | Upload project trees via `azure-storage-file-datalake` (`fabric/deploy.py`), and `PATCH` schedules via Fabric REST API (or inspect `run-list --schedule` first). |
| **DuckDB Iceberg** | `duckdb/duckdb-iceberg#1606`: `write.parquet.row-groups-per-file` is a no-op (rotates only by `write.target-file-size-bytes`). `#1842`: orphan removal does not delete on Azure/OneLake yet. | Size files via `write.target-file-size-bytes`; skip Azure orphan deletes in `maintain.py` until fixed upstream; verify Polars/Sail `write.parquet.*` support per release. |
| **Fabric Semantic Views API (preview)** | `POST .../semanticViews/{view}/publish?beta=true` compiles Ossie YAML natively, but preview blocks Lakehouses in Git-connected, deployment-pipeline, or private-link workspaces, and does not cover Warehouses. | Use `--mode semantic-view` by default on standalone Lakehouses (zero Node/`model.bim`/`fabric-cicd`), and `--mode tmsl` as fallback for Warehouses or Git-connected workspaces. |
| **Power BI & Fabric Apps SP Auth** | Power BI REST `executeQueries` returns 401 to Service Principals on Direct Lake SSO models. `microsoft/rayfin#89`: Fabric App backend functions return 500 when owned by a Service Principal. | Query DAX over XMLA (ADOMD.NET) in CI (`check_model.py`, `parity_model.py`); deploy function-backed Fabric Apps from an interactive owner login until resolved. |
