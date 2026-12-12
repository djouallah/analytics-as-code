-- The 288 five-minute times of a day (Polars): exact same schema as
-- dbt/models/duckdb/dimensions/dim_time.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['time'],
    tags=['powerbi']
) }}

{% if is_incremental() %}
{{ nothing_to_do() }}
{% else %}
SELECT
  CAST((minute // 60) * 100 + minute % 60 AS INT) AS time,
  CAST(minute AS INT) AS minute,
  CAST(minute // 60 AS INT) AS hour
FROM (SELECT unnest(generate_series(0, 1435, 5)) AS minute) t
{% endif %}
