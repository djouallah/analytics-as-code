-- Average price per region, whole month and hour of day (Polars): exact same Iceberg schema,
-- types and insert-only semantics as dbt/models/duckdb/marts/fct_region_hourly.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['REGIONID', 'month', 'hour'],
    schema='mart',
    tags=['powerbi']
) }}

{%- set to_write, held_min, held_max = pending_months() %}
{%- set held_next = (held_max + modules.datetime.timedelta(days=32)).replace(day=1) if held_max else none %}
{% if not to_write %}
{{ nothing_to_do() }}
{% else %}
WITH batch AS (
  SELECT
    r.REGIONID,
    m.month,
    CAST(r.time // 100 AS INT) AS hour,
    CAST(AVG(r.price) AS DECIMAL(18, 4)) AS price,
    CAST(COUNT(*) AS INT) AS intervals
  FROM {{ ref('fct_region') }} r
  JOIN {{ ref('dim_month') }} m ON r.date >= m.month AND r.date < m.month + INTERVAL 1 MONTH
  {%- if held_max %}
  WHERE (m.month > DATE '{{ held_max }}' OR m.month < DATE '{{ held_min }}')
    AND (r.date >= DATE '{{ held_next }}' OR r.date < DATE '{{ held_min }}')
  {%- endif %}
  GROUP BY r.REGIONID, m.month, CAST(r.time // 100 AS INT)
)

SELECT b.*
FROM batch b
{% if is_incremental() %}
LEFT JOIN (SELECT REGIONID, month, hour FROM {{ this }}) t
  ON t.REGIONID = b.REGIONID AND t.month = b.month AND t.hour = b.hour
WHERE t.REGIONID IS NULL
{% endif %}
{% endif %}
