# Analytics as Code

AI-written analytics stack over Australian electricity market (AEMO) data — a human only needs to understand the tests.

**Tutorial & Spec-Driven Workflow Site:** [djouallah.github.io/analytics-as-code](https://djouallah.github.io/analytics-as-code/) · **Live NEM Dashboard:** [nemtracker.github.io](https://nemtracker.github.io/)

![Architecture](doc/architecture.svg)

Every stage hands off an open format, so engines are interchangeable:

1. **Ingestion ([`ingestion/`](ingestion/)):** engine-neutral Python (`obstore`, `pyarrow`, `python-calamine`) downloads AEMO feeds and reference files into object storage and writes a **Parquet log** (`csv_archive_log.parquet`).
2. **Transformation (`dbt run`):** reads the Parquet log + archived files and writes `landing` and `mart` **Iceberg** tables — swappable between **LakeSail** (`--target sail`), **Spark + Gluten/Velox** (`--target velox`), **Polars** (`--target polars`), and **DuckDB**.
3. **Tests (`dbt test`):** validate the **Iceberg** tables (and Parquet log), independent of the transformation engine — data integrity and business logic, the contract a human reviews.
4. **Apache Ossie → Semantic Model:** one [Apache Ossie](https://github.com/apache/ossie) definition ([`semantic_model/ossie.yaml`](semantic_model/ossie.yaml)) over the tested **Iceberg** `mart` tables — relationships and DAX measures — published to a Power BI Direct Lake **Semantic Model**.
5. **BI, apps & data agents consume the semantic model:**
   - **Power BI reports**, **Fabric Data Agents**, and the **Fabric app** ([`powerbi_vertipaq/`](front_end/clients/fabric_apps/powerbi_vertipaq/)) query the published Power BI semantic model directly.
   - **DuckDB-WASM dashboards** compile `ossie.yaml` directly via `dax-sql`: the public **GitHub Pages dashboard** ([live](https://nemtracker.github.io/), [`/sql`](https://nemtracker.github.io/sql/)) over `.duckdb` exports ([`github_pages_duckdb/`](front_end/clients/github_pages_duckdb/)), and an internal Iceberg Fabric app ([`duckdb_iceberg/`](front_end/clients/fabric_apps/duckdb_iceberg/)).

## Repository Layout

- [`spec.md`](spec.md) — Human-owned project specification (inputs, grain, business rules, stack choices)
- [`ingestion/`](ingestion/) — Engine-neutral AEMO downloader & Parquet archive log (`ingest.py`)
- [`dbt/`](dbt/) — Multi-engine SQL models (`duckdb/`, `spark/`, `polars/`), engine `runners/`, `requirements/`, macros, and 146 data tests
- [`catalog/`](catalog/) — OneLake Iceberg catalog ops (`maintain.py`, `rebuild_table.py`, `check_parquet_layout.py`)
- [`fabric/`](fabric/) — Fabric workspace items (`items/`: lakehouse, notebook, pipelines) and `fab` deploy orchestrator (`deploy.py`)
- [`semantic_model/`](semantic_model/) — Single Apache Ossie model (`ossie.yaml`) and Power BI / `dax-sql` build, test, deploy & parity `scripts/`
- [`front_end/`](front_end/) — Shared dashboard UI (`shared/`), 3 supported [`clients/`](front_end/README.md), staging `build/`, and `parity/` test suite
- [`doc/`](doc/) — Technical architecture ([`ARCHITECTURE.md`](doc/ARCHITECTURE.md)), tracked platform/ecosystem gaps ([`BUGS.md`](doc/BUGS.md)), and SVG diagrams
- [`website/`](website/) — Tutorial & workflow site published to [djouallah.github.io/analytics-as-code](https://djouallah.github.io/analytics-as-code/)
- [`.github/skills/spec-driven-fabric-de/`](.github/skills/spec-driven-fabric-de/SKILL.md) — Agent skill encoding this spec-driven Fabric workflow for VS Code / Copilot / AI coding agents
