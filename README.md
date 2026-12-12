# Analytics as Code

AI-written analytics stack over Australian electricity market (AEMO) data — a human only needs to understand the tests.

![Architecture](doc/architecture.svg)

- **Ingestion (Python):** downloads AEMO feeds and reference data into object storage.
- **Transformation (`dbt run`):** builds `landing` and `mart` **Iceberg** tables on **DuckDB** (default) or **LakeSail** (`--target sail`).
- **Tests (`dbt test`):** independent of transformation, always on DuckDB — data integrity and business logic, the contract a human reviews.
- **Deliverable:** open **Iceberg** tables + one [Apache Ossie](https://github.com/apache/ossie) semantic model ([`semantic_model/ossie.yaml`](semantic_model/ossie.yaml)).
- **BI tools take it from there:**
  - **Power BI** (published from Ossie, Direct Lake) → reports or a Fabric app ([`front_end/fabric_app/`](front_end/fabric_app/)).
  - **GitHub dashboard** ([live](https://nemtracker.github.io/), [`/sql`](https://nemtracker.github.io/sql/)): DuckDB-WASM in the browser ([`front_end/`](front_end/)).

Details: [doc/ARCHITECTURE.md](doc/ARCHITECTURE.md)
