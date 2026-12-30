# Analytics as Code — the details

> None of the individual pieces here are new — dbt, DuckDB, Iceberg, GitHub Actions have all existed for years. What makes this kind of project possible now is that AI has made the cost of writing and maintaining code dramatically cheaper. Ideally, code like this can be deployed to any data platform — the platform's job becomes hosting, security, and isolation, while the logic stays portable in Git.

The entire analytics stack — ingestion, transformation, storage, semantic model, and visualization — is defined and deployed from a single Git repository. No servers to manage, no orchestrator to maintain. The only persistent layer is an **Iceberg REST catalog** (OneLake, a Microsoft Fabric lakehouse), which also holds the raw CSV archive and its Parquet log.

## Architecture

| Source Data | → | Ingestion | → | dbt (`landing` / `mart`) | → | Semantic model | → | Clients |
|:-----------:|---|:---------:|---|:------------------------:|---|:--------------:|---|:-------:|
| *AEMO & GitHub* | | *plain Python (`obstore`, `pyarrow`), Parquet log* | | *DuckDB, Sail, Velox, Polars, or Fabric Spark → OneLake Iceberg* | | *one Apache Ossie model (`ossie.yaml`): tables, relationships, DAX measures* | | *one page on 3 hosts + Power BI & AI agents* |

- **Ingestion (`ingestion/ingest.py`)** — engine-neutral Python (`obstore`, `pyarrow`, `python-calamine`). Downloads AEMO feeds and reference files into OneLake `Files/csv/` and maintains the durable Parquet archive log (`Files/csv_archive_log.parquet`).
- **Transformation (`dbt/`)** — swappable SQL engines: **Iceblood** (`iceblood`, hourly default on GitHub Actions; `iceblood_ci` for parity), **LakeSail** (`sail`), **DuckDB** (`prod`/`ci`), **Spark + Gluten/Velox** (`velox`), **Polars** (`polars`), and managed **Fabric Spark** (`fabricspark` via Livy).
- **Shared SQL.** Iceblood and DuckDB use the same model files and CSV options. Keep engine differences in macros: Iceblood uses `MIN`/`MAX` for date bounds and `CALL system.*` for maintenance rather than DuckDB's Iceberg extension functions.
- **Stable adapter checks.** Dispatch `dbt_stable.yml` to resolve the latest stable dbt and Iceblood packages, parse each adapter independently, and compare Iceblood with DuckDB on a runner-local archive. No OneLake credentials are used. The job checks a first load, replay and a new daily file with changed registration data, then runs both dbt test suites. The watermark compares filenames per model, not wall-clock commit times. Aggregate comparisons allow floating-point summation noise and one unit of decimal rounding (0.0001, or 0.001 for regional totals of rounded farm values). All other rows compare exactly.
- **Iceberg REST catalog** — the single persistent layer. All warehouse state lives here as Iceberg tables alongside the archived raw CSVs in object storage.
- **Fabric pipelines + GitHub Actions** — zero-secret OIDC schedulers: GitHub Actions run hourly `process_data.yml` (default `sail`), `build.yml` (CI + page deploy), `import_data.yml` (`.duckdb` export), daily `table_maintenance.yml` (21:15 UTC compaction + snapshot expiry, then `dbt test`), and dispatchable `deploy_fabric.yml` / `deploy_model.yml`; Fabric runs `run_pipeline` (hourly load + 21:00 UTC maintenance) and `test_pipeline` (daily 21:15 UTC `dbt test` → gated semantic model refresh).
- **One semantic model** — [Apache Ossie](https://github.com/apache/ossie) (`semantic_model/ossie.yaml`, `0.2.0.dev0`) over the Iceberg `mart` tables, with DAX measures. Every client reads through it.
- **The clients** — one shared HTML page (`front_end/shared/`) running on three engines (GitHub Pages DuckDB-WASM, Fabric App DuckDB-WASM over Iceberg, Fabric App Power BI VertiPaq), plus Power BI Direct Lake reports and AI agents. See [front_end/README.md](../front_end/README.md).

## Design Principles

- **Everything is code.** Models, tests, macros, pipelines, semantic model, and dashboard — all versioned in Git.
- **No running infrastructure.** Compute runs ephemerally in CI or Fabric notebooks; OneLake is the only persistent state.
- **Watermark-based incremental loads.** Each landing fact discovers pending files from `Files/csv_archive_log.parquet` minus `landing.processed_files` (appended by each fact's post-hook after commit).
- **Durable archive, no reconciliation code.** Raw gzipped CSVs and their Parquet log live in object storage, so an interrupted run leaves nothing to repair — the next pass picks up whatever remains.
- **Per-feed fault isolation.** An unreachable upstream feed logs `::warning::` and skips itself for that run; a failed write to OneLake raises.
- **Row-replacing merges where needed, insert-only by default.** OneLake accepts commits mixing data and delete files (DuckDB 2.0+): `dim_duid` updates changed unit attributes in place and `fct_curtailment_region` updates/deletes regional estimates atomically in one `MERGE`, while immutable history facts stay insert-only (`WHEN MATCHED DO NOTHING`). Schema changes or full refills use `catalog/rebuild_table.py` (DROP + CTAS refill).
- **Manifest-pruned mart dates.** Date bounds come from Iceberg manifests and are rendered as SQL literals so incremental mart scans prune data files without scanning full history.
- **Every reader runs in UTC.** `SETTLEMENTDATE` is AEST wall clock stored as TIMESTAMPTZ labelled UTC; `date` and `time` columns are calendar values independent of session zone.
- **3-layer CI on every change.** `build.yml` runs offline Python unit tests, `dbt build --target ci` (plain DuckDB with 2 files/feed), local `dax-sql` execution of all 63 Ossie measures against `ci.duckdb`, `page_lint.mjs`, and SQL-vs-DAX parity.
- **Tests gate BI refresh.** Hourly loads skip tests for speed; `test_pipeline` runs the full 146-test `dbt test` suite daily against live Iceberg tables and refreshes the Power BI semantic model only if tests pass.
- **Daily maintenance.** GitHub Actions `table_maintenance.yml` runs pure-SQL `dbt run-operation maintain_tables` at 21:15 UTC to compact small files and expire snapshots older than 1 day, then runs `dbt test`. The schedule uses DuckDB. For native Iceblood maintenance and tests, dispatch with `dbt_version=iceblood`, `run_maintain=true`, `run_tests=true`. The optional layout audit still uses DuckDB. Fabric's `run_pipeline` can run `catalog/maintain.py` as well when its load runs in Fabric. Orphan deletion on Azure is skipped pending `duckdb/duckdb-iceberg#1842`.

## Grain Reduction

Source data arrives at 5-minute resolution (rooftop solar every half hour). Raw Iceberg tables (`landing`) store everything as published (~1B raw rows, ~300M in the largest fact). Reporting tables (`mart`) pre-join price onto 5-minute unit output (`fct_summary`) and pre-aggregate by day and by month × hour of day:

- **In dbt:** every table a chart reads — aggregates included — is a materialized `mart` model (Direct Lake has no views). Rooftop solar is stored half-hourly as published in `fct_rooftop` and linearly interpolated as five units (`ROOFTOP_<region>`) in `fct_summary`.
- **At import time:** `front_end/clients/github_pages_duckdb/scripts/cache_catalog.py` copies `mart` tables verbatim into `.duckdb` files split to stay under GitHub's 100 MB file limit (half-year 5-minute files, 14-day `mart_today.duckdb`, dimensions, and aggregates).
- **In the model:** each quantity is one measure that routes between 5-minute and daily tables automatically (`[Reads 5 minutes]`). Daily tables store the exact sums (`output_mwh`, `charging_mwh`, `revenue`) so both grains return identical totals.
- **At query time:** the page reads 5-minute data up to 7 days (fetching only touched half-years, none for the default 3-day view) and daily/hourly tables beyond.

## How It Works

1. **Ingest** — `ingestion/ingest.py` downloads AEMO and reference files into OneLake `Files/csv/` and updates `Files/csv_archive_log.parquet`.
2. **Transform** — dbt SQL models (`duckdb/`, `spark/`, or `polars/`) load new archived CSVs incrementally into `landing`.
3. **Model** — dbt `mart` models deduplicate, filter (`INTERVENTION = 0`), and pre-aggregate; `semantic_model/ossie.yaml` defines relationships and DAX measures once.
4. **Serve** — Power BI (Direct Lake) and the Fabric Iceberg app read OneLake directly; `cache_catalog.py` exports `.duckdb` copies for public GitHub Pages.
5. **Visualize** — `front_end/shared/index.html` asks structured queries of the model's fields, compiled to DAX and SQL by `dax-sql`, and renders the results with zero client-side arithmetic.

## The clients

See [front_end/README.md](../front_end/README.md) for the client comparison table and folder structure. One shared page (`front_end/shared/`) serves all three hosts by swapping only `storage/data.js`:

| Layer | Here | In a real product |
|---|---|---|
| Consumer | `front_end/shared/index.html` | the BI tool |
| Query language | structured query objects (`frontend/queries.js`), or SQL-over-model (`/sql/`) | DAX, MDX, VizQL, Malloy |
| Semantic model | `semantic_model/ossie.yaml` (Apache Ossie `0.2.0.dev0` + `POWER_BI` extensions) | Tabular (TMSL/TMDL), LookML, MetricFlow |
| Compiler | [`dax-sql`](https://github.com/djouallah/dax-sql) | Formula engine, MetricFlow, Cube, Malloy |
| Engine | DuckDB-WASM 2.0.1 (or VertiPaq in Fabric) | Warehouse, VertiPaq, Hyper |
| Storage | `front_end/shared/storage/` + host `storage/data.js` | Lakehouse / warehouse connection |

- **Query surface:** visuals ask for model fields (`select`, `where`, `having`, `totals`, `orderBy`, `top`) — never raw SQL or arbitrary DAX. Both the DAX object page (`/`) and the SQL-over-model page (`/sql/`, `SELECT ... AGG("measure") FROM model`) compile through `dax-sql` into the same logical plan.
- **Explore tab:** opens on **Model** (interactive star-schema viewer over `ossie.json`) and **Pivot** (drag-and-drop builder backed by SQL-over-model), with **Show SQL** for ad-hoc DuckDB SQL + `EXPLAIN ANALYZE` profiling.
- **Parity & lint checks:** `front_end/parity/page_lint.mjs` forbids arithmetic in page/query JS; `front_end/parity/repo.test.mjs` and `semantic_model/scripts/test_ossie_measures.mjs` execute every measure locally on DuckDB; `front_end/parity/sql_page.mjs` holds `/sql/` to `/`; `front_end/parity/page_queries.mjs` + `semantic_model/scripts/parity_model.py` verify DuckDB results against live Power BI over XMLA (`deploy_model.yml` with `parity=true`).
- **Fabric apps (Rayfin):** `duckdb_iceberg/` reads OneLake Iceberg tables in the browser using a short-lived read-only SAS signed by `openCatalog` (cached in OPFS, zero token in browser); `powerbi_vertipaq/` sends DAX directly to the workspace's deployed `nem` semantic model via a delegated Rayfin connector. Both are deployed per workspace by `deploy_fabric.yml` (or `rayfin up` interactively).

## Project Structure

```
├── spec.md               # Human-owned spec (inputs, grain, business rules, tools)
├── ingestion/            # Engine-neutral AEMO downloader & Parquet archive log + unit tests
├── dbt/                  # Multi-engine SQL models, runners, requirements, macros & 146 tests
│   ├── models/
│   │   ├── duckdb/       #   DuckDB dialect models (24 models)
│   │   ├── spark/        #   Spark SQL models shared by Sail, Velox & Fabric Spark (24 models)
│   │   └── polars/       #   Polars SQL models (24 models)
│   ├── runners/          #   run_sail.py, run_velox.py, run_polars.py
│   ├── requirements/     #   duckdb.txt, iceblood.txt, sail.txt, velox.txt, polars.txt, fabricspark.txt, dwh.txt
│   ├── macros/           #   Iceberg/adapter overrides, pending-files, date-bounds, maintain_tables
│   ├── tests/            #   Data integrity & business-logic assertions
│   ├── dbt_project.yml
│   └── profiles.yml      #   ci / dev / prod / iceblood / iceblood_ci / sail / velox / polars / fabricspark / dwh / v2 / maintain
├── catalog/              # OneLake Iceberg ops (maintain.py, rebuild_table.py, check_parquet_layout.py)
├── fabric/               # Fabric deploy orchestrator (deploy.py) & items/ (lakehouse, notebook, pipelines)
├── semantic_model/       # Apache Ossie model (ossie.yaml) + dax-sql/Power BI scripts/
├── front_end/            # Shared UI (shared/), 3 clients/, build/, parity/
├── website/              # Tutorial & workflow static site (pages.yml)
├── doc/                  # ARCHITECTURE.md, BUGS.md, architecture.svg, workflow.svg
├── package.json          # Shared Node deps (dax-sql, yaml)
└── .github/
    ├── skills/           # Reusable VS Code / Copilot agent skill (spec-driven-fabric-de)
    └── workflows/        # Zero-secret OIDC CI/CD workflows
```

## Limits

- **GitHub Pages: 100 MB per file, ~1 GB per site.** Data files are ~880 MB and grow ~125 MB/year; `squash_deploy_repo.yml` squashes deploy repo history weekly. Daily imports rebuild aggregates + the latest two half-years (`all_periods=true` for full history).
- **Browser constraints.** DuckDB-WASM runs single-threaded (~4 GB tab memory ceiling; multi-threaded WASM requires cross-origin isolation, which breaks Fabric SSO popups). History files are downloaded whole into OPFS rather than range-read over HTTP.
- **Compiler overhead.** Generic DAX-to-SQL compilation writes larger SQL than hand-tuned queries (~1.6× slower on one thread), trading raw speed for one governed definition across clients.
- **Append-only history facts.** `dim_duid` and `fct_curtailment_region` update in place, while 5-minute history facts (`fct_summary`, `fct_scada`, etc.) remain insert-only so AEMO restatements require a targeted `rebuild=<table>`.
- **Maintenance visibility.** `catalog/maintain.py` never fails the pipeline; issues surface only in `Files/logs/maintain.log`.
- **Fabric app limits.** Table-level sharing only (no RLS/CLS), sign-in required, and Rayfin restricts deploys of an item to its owner (so CI and laptop each deploy their own item).

## Open items

**Waiting on upstream** (see [doc/BUGS.md](BUGS.md) for full Fabric/CLI/ecosystem list):
- `duckdb/duckdb-iceberg#1842`: orphan file removal on Azure/OneLake.
- Native browser `iceberg`/`azure` extensions in DuckDB-WASM (see "Reading the catalog from the browser" below).
- AEMO publishing `ROOFTOP_PV_ACTUAL_PRED`/`_RUN` (5-minute replacement for `ROOFTOP_PV_ACTUAL`).

**Possible improvements**
- Dynamic filter pushdown into Iceberg manifests would make the literal-dates macros
  unnecessary.
- Correct instants at the writer would remove the "every reader in UTC" rule; it means
  rebuilding the seven facts.

### What SQL would need

No open-source language and runtime has DAX's semantics, so SQL with WHERE parameters is
always the shortest path for an AI writing a client: each chart is correct on its own, and
what is lost is one definition across clients. Five additions would make the right path the
easy one, each replacing work the compiler does:

1. **Measures in the catalog:** `CREATE MEASURE fct_summary.capacity_factor AS ...`,
   called by name, evaluated in the query's context. *Replaces:* inlining.
2. **Relationships that carry filters:** a filter on a dimension reaches every related
   fact; a filter on one fact's column stays there. *Replaces:* the per-fact CTEs.
3. **Context modifiers:** Calcite's `AT` ("Measures in SQL", Hyde, 2024),
   `revenue AT (SET date = date - 1)`, `AT (ALL region)`. *Replaces:* `KEEPFILTERS`,
   `ALLSELECTED`, `DATESBETWEEN`.
4. **Grain inside the measure**, and aggregate tables the engine routes to on its own.
   *Replaces:* the per-unit two-level query, `[Reads 5 minutes]`, `wholeDays`.
5. **A query surface for visuals:** group, filter, name measures, nothing else, with
   filters as structured values. *Replaces:* the page's query objects.

```sql
SELECT region, date, capacity_factor, renewable_share,
       revenue AT (SET date = date - 1) AS revenue_prev
FROM SEMANTIC nem
WHERE date BETWEEN ? AND ?          -- reaches every fact through relationships
GROUP BY region, date;
```

Calcite's proposal covers 1, 3 and part of 4; Malloy, dbt MetricFlow and Cube cover parts
of 1 and 2. None ships all five in an embeddable engine. DuckDB, which already runs in the
browser, is the natural place.

### Reading the catalog from the browser

- **Authentication works.** A page signs the user in with MSAL.js (PKCE, an SPA app
  registration, no client secret) and asks for `https://storage.azure.com/user_impersonation`.
  That one token is what the OneLake Iceberg endpoint and the storage both accept: the
  reader's own, for about an hour, reaching only what they can read.
- **CORS passes** for the catalog (`onelake.table.fabric.microsoft.com/iceberg`), a file
  read with a Range header (`onelake.dfs...`) and the user-delegation-key call
  (`onelake.blob...`), with `Authorization: Bearer`.
- **What's missing is the engine.** DuckDB-WASM's extensions include neither `iceberg` nor
  `azure`. OneLake's metadata points at `abfss://` paths, so it needs the azure extension in
  WASM, or the iceberg extension reading `https://` with a Bearer header or a SAS.
- **When it lands:** the Fabric app's SAS function and its owner-only deploy go away, and
  recent data can come live from the catalog. The public page, which has no reader identity,
  is not covered.

## Setup

### Environment Variables

The catalog is the **OneLake Iceberg REST catalog** (a Microsoft Fabric lakehouse). In CI the
values come from GitHub repository **variables** (`WS_ID`, `LH_ID`, `AZURE_TENANT_ID`,
`AZURE_CLIENT_ID` — public identifiers, no secrets) plus a per-run token minted after an OIDC
federated `azure/login`. The Fabric app's deploys add `LAKE_TENANT_ID`,
and `LAKE_CLIENT_ID`.

| Variable | Description |
|----------|-------------|
| `ONELAKE_ENDPOINT` | `https://onelake.table.fabric.microsoft.com/iceberg` |
| `WAREHOUSE_PATH` | `{workspace_id}/{lakehouse_id}` |
| `ONELAKE_TOKEN` | Short-lived Azure storage token (minted per run, never stored) |
| `FILES_PATH` | `abfss://{workspace_id}@onelake.dfs.fabric.microsoft.com/{lakehouse_id}/Files` — where the CSV archive and its log live. Required off the `ci` target |
| `download_limit` | Files fetched per feed per run (default 2; the workflow uses 200) |
| `process_limit` | Files loaded per fact model per run (default 1000; the workflow uses 300) |
| `AZURE_TRANSPORT_OPTION_TYPE`, `CURL_CA_INFO` | `curl` and the CA bundle, on GitHub runners only |
| `ALL_PERIODS` | `true` copies every half-year file into the dashboard's files, not only the latest two (Import Data on dispatch) |
| `GITHUB_TOKEN` | Authenticated GitHub API calls for the backfill listings and the DUID registration list; the workflows pass it, since anonymous calls from shared runners get rate-limited |
| `NEMTRACKER_TOKEN` | The one secret: pushes the dashboard to its GitHub Pages repo |

### Local Development

```bash
pip install -r ingestion/requirements.txt -r dbt/requirements/duckdb.txt

# Validate the models on plain DuckDB (no catalog needed). It runs the download
# for real: two files per feed, archived under /tmp.
python ingestion/ingest.py
dbt build --target ci --project-dir dbt --profiles-dir dbt
```

The `dev` target is not a sandbox: it attaches the same catalog as `prod` and writes the
same `landing` and `mart` tables. To use it against a lakehouse of your own (`az login` with
an identity that can access the Fabric workspace):

```bash
az login
export ONELAKE_ENDPOINT=https://onelake.table.fabric.microsoft.com/iceberg
export WAREHOUSE_PATH=<workspace-guid>/<lakehouse-guid>
export FILES_PATH=abfss://<workspace-guid>@onelake.dfs.fabric.microsoft.com/<lakehouse-guid>/Files
export ONELAKE_TOKEN=$(az account get-access-token --resource https://storage.azure.com/ --query accessToken -o tsv)
dbt build --target dev --project-dir dbt --profiles-dir dbt
```

### The Fabric App

You need a Fabric workspace with a lakehouse:

- Workspace settings → OneLake → turn on **Authenticate with OneLake user-delegated SAS tokens**
  (off by default; the tenant setting *Use short-lived user-delegated SAS tokens* is on by default).
- The owner of the Fabric app item must be able to read the lakehouse.

Everything else is Rayfin — see the
[Rayfin documentation](https://learn.microsoft.com/fabric/embedded/rayfin/overview):

```bash
npm ci
cd front_end/clients/fabric_apps && npm ci
cd duckdb_iceberg && npm ci --prefix rayfin/functions
npx rayfin login      # sign in to Fabric
npx rayfin up         # build + deploy to Fabric static hosting; prints the hosting URL

# once, after the first deploy: the catalog the app reads (an app setting, no credential)
echo -n https://onelake.table.fabric.microsoft.com/iceberg/<workspace id>/<lakehouse id> \
  | npx rayfin secret set CATALOG_URL --stdin
```

The tables are the ones the semantic model names, read from that catalog as they are. Then open
the app in the Fabric portal or in its own tab.
