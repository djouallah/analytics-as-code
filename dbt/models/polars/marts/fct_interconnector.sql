-- Interconnector flow & limits per 5 minutes (Polars): exact same Iceberg schema, types and
-- insert-only semantics as dbt/models/duckdb/marts/fct_interconnector.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['interconnector', 'date', 'time'],
    schema='mart',
    tags=['powerbi']
) }}

WITH batch AS (
  SELECT
    INTERCONNECTORID AS interconnector,
    MAX(DATE) AS date,
    CAST(strftime(SETTLEMENTDATE, '%H%M') AS INT) AS time,
    CAST(MAX(MWFLOW) AS DECIMAL(18, 4)) AS mw,
    CAST(MAX(EXPORTLIMIT) AS DECIMAL(18, 4)) AS export_limit,
    CAST(MAX(IMPORTLIMIT) AS DECIMAL(18, 4)) AS import_limit
  FROM {{ ref('fct_interconnector_today') }}
  WHERE INTERVENTION = 0
  GROUP BY INTERCONNECTORID, SETTLEMENTDATE
)

SELECT b.*
FROM batch b
{% if is_incremental() %}
LEFT JOIN (SELECT interconnector, date, time FROM {{ this }}) t
  ON t.interconnector = b.interconnector AND t.date = b.date AND t.time = b.time
WHERE t.interconnector IS NULL
{% endif %}
