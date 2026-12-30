-- Average price per region, whole month and hour of day (Sail): exact same Iceberg schema,
-- types and logic as dbt/models/duckdb/marts/fct_region_hourly.sql.
{{ config(merge_config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['REGIONID', 'month', 'hour'],
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    schema='mart',
    tags=['powerbi']
)) }}

{%- set to_write, held_min, held_max = pending_months() %}
{%- set held_next = (held_max + modules.datetime.timedelta(days=32)).replace(day=1) if held_max else none %}
{% if not to_write %}
{{ nothing_to_do() }}
{% else %}
SELECT
  r.REGIONID,
  m.month,
  CAST(r.time DIV 100 AS INT) AS hour,
  CAST(AVG(r.price) AS DECIMAL(18, 4)) AS price,
  CAST(COUNT(*) AS INT) AS intervals
FROM {{ ref('fct_region') }} r
JOIN {{ ref('dim_month') }} m ON r.date >= m.month AND r.date < add_months(m.month, 1)
{%- if held_max %}
WHERE (m.month > DATE '{{ held_max }}' OR m.month < DATE '{{ held_min }}')
  AND (r.date >= DATE '{{ held_next }}' OR r.date < DATE '{{ held_min }}')
{%- endif %}
GROUP BY r.REGIONID, m.month, CAST(r.time DIV 100 AS INT)
{% endif %}
