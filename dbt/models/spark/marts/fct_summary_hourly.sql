-- Output energy per unit, whole month and hour of day (Sail): exact same Iceberg schema,
-- types and logic as dbt/models/duckdb/marts/fct_summary_hourly.sql.
{{ config(merge_config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['DUID', 'month', 'hour'],
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    schema='mart',
    tags=['powerbi']
)) }}

{%- set to_write, held_min, held_max = pending_months() %}
{% if not to_write and not var('backfill_rooftop', false) %}
{{ nothing_to_do() }}
{% else %}
WITH
months AS (
  SELECT month, add_months(month, 1) AS next_month
  FROM {{ ref('dim_month') }}
  {% if is_incremental() %}
  WHERE month NOT IN (SELECT DISTINCT month FROM {{ this }})
  {% endif %}
  ORDER BY month DESC
  LIMIT 12
){% if var('backfill_rooftop', false) and is_incremental() %},

held AS (
  SELECT month, add_months(month, 1) AS next_month
  FROM (SELECT DISTINCT month FROM {{ this }}) t
){% endif %}

SELECT
  s.DUID,
  m.month,
  CAST(s.time DIV 100 AS INT) AS hour,
  CAST(SUM(s.mw) / 12.0 AS DECIMAL(18, 4)) AS mwh
FROM {{ ref('fct_summary') }} s
JOIN months m ON s.date >= m.month AND s.date < m.next_month
WHERE s.mw > 0
  AND s.date >= (SELECT MIN(month) FROM months)
  AND s.date < (SELECT MAX(next_month) FROM months)
GROUP BY s.DUID, m.month, CAST(s.time DIV 100 AS INT)
{%- if var('backfill_rooftop', false) and is_incremental() %}

UNION ALL

SELECT
  s.DUID,
  m.month,
  CAST(s.time DIV 100 AS INT) AS hour,
  CAST(SUM(s.mw) / 12.0 AS DECIMAL(18, 4)) AS mwh
FROM {{ ref('fct_summary') }} s
JOIN held m ON s.date >= m.month AND s.date < m.next_month
WHERE s.mw > 0
  AND startswith(s.DUID, 'ROOFTOP_')
GROUP BY s.DUID, m.month, CAST(s.time DIV 100 AS INT)
{%- endif %}
{% endif %}
