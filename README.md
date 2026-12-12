# Analytics as Code

AI-written analytics stack over Australian electricity market (AEMO) data — a human only needs to understand the tests.

![Architecture](doc/architecture.svg)

Every stage hands off an open format, so engines are interchangeable:

1. **Ingestion ([`ingestion/`](ingestion/)):** engine-neutral Python (`obstore`, `pyarrow`, `python-calamine`) downloads AEMO feeds and reference files into object storage and writes a **Parquet log** (`csv_archive_log.parquet`).
2. **Transformation (`dbt run`):** reads the Parquet log + archived files and writes `landing` and `mart` **Iceberg** tables — swappable between **LakeSail** (`--target sail`), **Spark + Gluten/Velox** (`--target velox`), **Polars** (`--target polars`), and **DuckDB**.
3. **Tests (`dbt test`):** validate the **Iceberg** tables (and Parquet log), independent of the transformation engine — data integrity and business logic, the contract a human reviews.
4. **Semantic model:** one [Apache Ossie](https://github.com/apache/ossie) model ([`semantic_model/ossie.yaml`](semantic_model/ossie.yaml)) over the tested **Iceberg** `mart` tables — relationships and DAX measures.
5. **BI, apps & AI agents consume the semantic model:**
   - **GitHub dashboard** ([live](https://nemtracker.github.io/), [`/sql`](https://nemtracker.github.io/sql/)): DuckDB-WASM in the browser ([`front_end/`](front_end/)).
   - **AI agents:** query the Apache Ossie semantic model directly.
   - **Power BI** (published from Ossie, Direct Lake) → reports or a Fabric app ([`front_end/fabric_app/`](front_end/fabric_app/)).

Details: [doc/ARCHITECTURE.md](doc/ARCHITECTURE.md)
