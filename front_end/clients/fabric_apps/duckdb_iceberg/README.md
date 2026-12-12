# Fabric App on DuckDB-WASM + OneLake Iceberg

Internal Microsoft Fabric app ([Rayfin](https://www.npmjs.com/package/@microsoft/rayfin-cli)) that runs the shared dashboard ([`../../../shared/`](../../../shared/)) in the browser on DuckDB-WASM, reading the `mart` Iceberg tables directly from OneLake with no `.duckdb` export step.

## How It Works

- `rayfin/functions/src/function_app.ts` (`openCatalog`) asks the OneLake Iceberg REST catalog (`CATALOG_URL`) for each table's current `metadata.json` location and signs a short-lived read-only user-delegation SAS on `Tables/`.
- `site/storage/` (`data.js`, `catalog.js`, `prefetch.js`, `snapshots.js`, `blockcache.js`) plans Iceberg snapshots in the browser, caches Parquet files in OPFS, and exposes `v_<table>` views to a pool of DuckDB-WASM workers.
- Built by [`../common/build.mjs`](../common/build.mjs) (shared with [`../powerbi_vertipaq/`](../powerbi_vertipaq/)).

## Deploying from a Laptop

> Note: CI deployment (`deploy_fabric.yml`) deploys the item, but Fabric currently returns HTTP 500 on function calls for service-principal-owned apps (`microsoft/rayfin#89`). Deploy from an interactive login for a working app:

```bash
npm ci
cd front_end/clients/fabric_apps && npm ci
cd duckdb_iceberg && npm ci --prefix rayfin/functions
npx rayfin login
npx rayfin up --yes --output json

# Once, on a new app item:
echo -n https://onelake.table.fabric.microsoft.com/iceberg/<ws-id>/<lh-id> | npx rayfin secret set CATALOG_URL --stdin
npx rayfin up functions deploy
```
