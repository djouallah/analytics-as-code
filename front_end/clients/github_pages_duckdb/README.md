# GitHub Pages Client (DuckDB-WASM)

Public dashboard at [nemtracker.github.io](https://nemtracker.github.io/) (and [`/sql/`](https://nemtracker.github.io/sql/)).

Runs DuckDB-WASM in the browser over static `.duckdb` exports of the `mart` Iceberg tables, cached in OPFS.

## Contents

- [`storage/`](./storage/) — Browser data source staged into the shared dashboard's `storage/` folder (`data.js`, `history.js`, `views.js`).
- [`scripts/`](./scripts/) — Export and deployment scripts:
  - `cache_catalog.py` — Exports Iceberg `mart` tables into `mart_dim.duckdb`, `mart_today.duckdb`, `mart_agg.duckdb`, and half-year `mart_<YYYY>_h<N>.duckdb` files (`import_data.yml`).
  - `deploy_pages.sh` — Publishes staged pages or data files to `NemTracker/nemtracker.github.io` (`build.yml`, `import_data.yml`).
  - `squash_deploy_repo.sh` — Weekly single-commit history squash of `NemTracker/nemtracker.github.io` (`squash_deploy_repo.yml`).

## Query Variants Published

Both routes are staged from [`../../shared/`](../../shared/) by [`../../build/stage_pages.mjs`](../../build/stage_pages.mjs):
- `/` — Structured query objects → DAX → SQL (`shared/queries/dax/`), plus `/how/` and `/dag/`.
- `/sql/` — SQL-over-model (`SELECT ... FROM model`) → SQL (`shared/queries/sql/`).
