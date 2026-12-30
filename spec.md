# Analytics as Code — Project Specification (`spec.md`)

Use latest stable dbt Core, adapters, Fusion and Iceblood without version pins. Iceblood shares the DuckDB SQL models and is the default for hourly and manual Process Data runs. Verify engine changes with isolated CI parity before rollout.

## 1. What I Have
- Volatile public Australian Energy Market Operator (AEMO) feeds on `nemweb.com.au` and GitHub (`djouallah/aemo_data`):
  - 5-minute generation SCADA (`PUBLIC_DAILY`, intraday `Dispatch_SCADA`)
  - 5-minute regional price, demand, interchange & semi-scheduled availability (`PUBLIC_DAILY`, intraday `DispatchIS_Reports`, monthly MMSDM `INTERCONNECTORRES`)
  - Half-hourly rooftop solar estimates (`ROOFTOP_PV/ACTUAL`, weekly & monthly archives)
  - Generator registration & MMSDM reference tables (`registration.csv`, `duid_unregistered.csv`, `genunits.csv`, `dualloc.csv`, `interconnector.csv`)

## 2. What I Want
- **Raw archive (`Files/`):** Untouched gzipped CSVs + durable Parquet archive log (`Files/csv_archive_log.parquet`).
- **Landing schema (`landing`):** Incremental raw facts (`fct_scada`, `fct_price`, `fct_scada_today`, `fct_price_today`, `fct_interconnector_today`, `fct_regionsum_today`, `fct_rooftop_pv`) + watermark (`processed_files`).
- **Mart schema (`mart`):** Star schema for Power BI Direct Lake & web clients:
  - Dimensions: `dim_calendar`, `dim_duid`, `dim_region`, `dim_interconnector`, `dim_time`, `dim_month`
  - 5-minute & daily/hourly facts: `fct_summary`, `fct_region`, `fct_interconnector`, `fct_rooftop`, `fct_curtailment`, `fct_curtailment_region`, `fct_summary_daily`, `fct_region_daily`, `fct_summary_hourly`, `fct_region_hourly`
- **One semantic model (`semantic_model/ossie.yaml`):** All relationships and DAX measures defined once, serving Power BI Direct Lake, public GitHub Pages (DuckDB-WASM), and internal Fabric Apps (Iceberg & VertiPaq).

## 3. Business Rules (Enforced by Automated Tests)
- Keep source tables raw as published; never interpolate or reshape in `landing`.
- Every `mart` table uses the pricing run only (`INTERVENTION = 0`), excludes 0 MW unit rows, and deduplicates overlapping files to 1 row per grain key.
- Rooftop solar is stored half-hourly as published in `fct_rooftop` (`QI = 0` is missing, not 0) and linearly interpolated as 5 units (`ROOFTOP_<region>`) in `fct_summary`; `[Units]` and `[Capacity MW]` exclude those 5 units.
- Curtailment applies strictly to `Classification = 'Semi-Scheduled'` units (never by fuel alone, since batteries like `HPR1` can be registered under Wind), satisfies `0 <= curtailed_mwh <= available_mwh`, and AEMO regional fallback estimates appear strictly after settled farm dates.
- Energy accounting: `output_mwh >= 0`, `charging_mwh <= 0`, `mwh = output_mwh + charging_mwh`, and daily/hourly rollups reconcile to 5-minute `fct_summary` and `fct_region`.
- `dim_duid` keeps one consistent case-insensitive spelling per station/participant/technology (matching VertiPaq case-insensitivity).
- No UI client may compute figures in JavaScript (`front_end/parity/page_lint.mjs`: 0 arithmetic operations).

## 4. Architecture & Tool Choices
- **Ingestion:** Engine-neutral Python (`ingestion/ingest.py`: `obstore`, `pyarrow`, `python-calamine`) with per-feed fault isolation and offline unit tests (`ingestion/test_ingest.py`).
- **Transformations & Tests:** Declarative SQL + dbt (`dbt/models/{duckdb,spark,polars}/`, 146 data & business tests in `dbt/tests/`), writing Iceberg tables to OneLake (plus `fabricspark` Livy over `spark/` and a `dwh` profile wired for future T-SQL models under `dbt/models/dwh/`).
- **Direct Lake Parquet Layout & Maintenance:** Audit with `catalog/check_parquet_layout.py` (target 2–6M row groups, global sort, dictionary encoding, `readHeavyForPBI` on Fabric Spark); daily compaction & snapshot expiry via `catalog/maintain.py` (and pure-SQL `dbt run-operation maintain_tables`).
- **Semantic Model:** Apache Ossie (`semantic_model/ossie.yaml`, `0.2.0.dev0`), verified locally on `ci.duckdb` via `dax-sql` (`semantic_model/scripts/test_ossie_measures.mjs`) and published to Fabric via `--mode tmsl` (`ossie_to_bim.mjs` + `fabric-cicd`, required for Service Principals & `POWER_BI` extensions; `--mode semantic-view` supported for interactive Lakehouse preview publish).
- **Deployment & CI/CD:** Local dev in VS Code with Git (`az login` + offline `ci.duckdb`); solo developers can deploy directly from a laptop (`fabric/deploy.py`), while teams add PR gates (`build.yml`) and zero-secret OIDC Service Principal deploys (`ms-fabric-cli` `fab deploy` + Fabric REST API). Power BI semantic model refresh is gated on green `dbt test` (`test_pipeline`).
