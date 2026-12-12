# Front End

One shared web dashboard UI ([`shared/`](./shared/)) compiled against the single semantic model ([`../semantic_model/ossie.yaml`](../semantic_model/ossie.yaml)) and deployed to **3 supported clients**:

| Client | Folder | Audience | Query Engine | Data Source | Query Routes | Deployed By |
|---|---|---|---|---|---|---|
| **GitHub Pages (DuckDB-WASM)** | [`clients/github_pages_duckdb/`](./clients/github_pages_duckdb/) | Public ([nemtracker.github.io](https://nemtracker.github.io/)) | DuckDB-WASM in browser | Exported `.duckdb` files (`mart_dim`, `mart_today`, `mart_agg`, `mart_<year>_h<N>`) | `/` (DAX query objects) & `/sql/` (SQL-over-model) | `build.yml`, `import_data.yml` |
| **Fabric App — DuckDB on Iceberg** | [`clients/fabric_apps/duckdb_iceberg/`](./clients/fabric_apps/duckdb_iceberg/) | Internal (Fabric SSO) | DuckDB-WASM in browser | OneLake Iceberg `mart` tables read directly via read-only SAS + OPFS cache | `/` (DAX query objects) | Laptop `rayfin up` (`deploy_fabric.yml` blocked by microsoft/rayfin#89) |
| **Fabric App — Power BI / VertiPaq** | [`clients/fabric_apps/powerbi_vertipaq/`](./clients/fabric_apps/powerbi_vertipaq/) | Internal (Fabric SSO) | VertiPaq (Power BI Direct Lake) | Deployed `nem` semantic model via Rayfin `fabric-semanticmodel` connector (no DuckDB/SQL) | `/` (DAX query objects) | `deploy_fabric.yml` |

*(Power BI reports and AI agents also consume `semantic_model/ossie.yaml` directly, outside `front_end/`.)*

## Folder Layout

- [`shared/`](./shared/) — The single dashboard UI written once (`index.html`, `frontend/`, `semantic/query.js`, shared `storage/` helpers, generated dbt docs in `dag/`), plus the two query-language overlays under `queries/` (`dax/` and `sql/`).
- [`clients/`](./clients/) — One folder per supported host/engine. Each client only provides how the browser connects to data (`storage/data.js`, plus host deployment config/scripts).
- [`build/`](./build/) — Staging & cache-busting build helpers (`stage_pages.mjs`, `stamp_build.mjs`) used by all three clients.
- [`parity/`](./parity/) — Offline compiler tests (`repo.test.mjs`), no-arithmetic lint (`page_lint.mjs`), SQL-vs-DAX parity (`sql_page.mjs`), Power BI parity extraction (`page_queries.mjs`), and A/B compiler benchmarks (`compiler_ab.mjs`).

## Local Preview (GitHub Pages build)

```bash
npm ci
node front_end/build/stage_pages.mjs ./dist local
# Put exported data/ (.duckdb files + mart_manifest.json) under ./dist/data/ and serve ./dist/
```
