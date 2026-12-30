-- Interconnector flow & limits per 5 minutes (Sail): exact same Iceberg schema, types and
-- logic as dbt/models/duckdb/marts/fct_interconnector.sql.
{{ config(merge_config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['interconnector', 'date', 'time'],
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    schema='mart',
    tags=['powerbi']
)) }}

SELECT
  INTERCONNECTORID AS interconnector,
  MAX(DATE) AS date,
  CAST(date_format(SETTLEMENTDATE, 'HHmm') AS INT) AS time,
  CAST(MAX(MWFLOW) AS DECIMAL(18, 4)) AS mw,
  CAST(MAX(EXPORTLIMIT) AS DECIMAL(18, 4)) AS export_limit,
  CAST(MAX(IMPORTLIMIT) AS DECIMAL(18, 4)) AS import_limit
FROM {{ ref('fct_interconnector_today') }}
WHERE INTERVENTION = 0
GROUP BY INTERCONNECTORID, SETTLEMENTDATE
