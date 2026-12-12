-- Output energy per unit, whole month and hour of day (Polars): exact same Iceberg schema,
-- types and insert-only semantics as dbt/models/duckdb/marts/fct_summary_hourly.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['DUID', 'month', 'hour'],
    schema='mart',
    tags=['powerbi']
) }}

{%- set to_write, held_min, held_max = pending_months() %}
{% if not to_write and not var('backfill_rooftop', false) %}
{{ nothing_to_do() }}
{% else %}
WITH
months AS (
  SELECT month, month + INTERVAL 1 MONTH AS next_month
  FROM {{ ref('dim_month') }}
  {% if is_incremental() %}
  WHERE month NOT IN (SELECT DISTINCT month FROM {{ this }})
  {% endif %}
  ORDER BY month DESC
  LIMIT 12
){% if var('backfill_rooftop', false) and is_incremental() %},

held AS (
  SELECT month, month + INTERVAL 1 MONTH AS next_month
  FROM (SELECT DISTINCT month FROM {{ this }}) t
){% endif %},

batch AS (
  SELECT
    s.DUID,
    m.month,
    CAST(s.time // 100 AS INT) AS hour,
    CAST(SUM(s.mw) / 12.0 AS DECIMAL(18, 4)) AS mwh
  FROM {{ ref('fct_summary') }} s
  JOIN months m ON s.date >= m.month AND s.date < m.next_month
  WHERE s.mw > 0
    AND s.date >= (SELECT MIN(month) FROM months)
    AND s.date < (SELECT MAX(next_month) FROM months)
  GROUP BY s.DUID, m.month, CAST(s.time // 100 AS INT)
  {%- if var('backfill_rooftop', false) and is_incremental() %}

  UNION ALL

  SELECT
    s.DUID,
    m.month,
    CAST(s.time // 100 AS INT) AS hour,
    CAST(SUM(s.mw) / 12.0 AS DECIMAL(18, 4)) AS mwh
  FROM {{ ref('fct_summary') }} s
  JOIN held m ON s.date >= m.month AND s.date < m.next_month
  WHERE s.mw > 0
    AND starts_with(s.DUID, 'ROOFTOP_')
  GROUP BY s.DUID, m.month, CAST(s.time // 100 AS INT)
  {%- endif %}
)

SELECT b.*
FROM batch b
{% if is_incremental() %}
LEFT JOIN (SELECT DUID, month, hour FROM {{ this }}) t
  ON t.DUID = b.DUID AND t.month = b.month AND t.hour = b.hour
WHERE t.DUID IS NULL
{% endif %}
{% endif %}
