-- Daily energy and revenue per unit (Polars): exact same Iceberg schema, types and
-- insert-only semantics as dbt/models/duckdb/marts/fct_summary_daily.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['DUID', 'date'],
    schema='mart',
    tags=['powerbi']
) }}

{%- set summary_min, summary_max = date_bounds(ref('fct_summary'), 'date') %}
{%- set ranges = pending_day_ranges(floor=summary_min, lookback=30) %}
{%- set backfill_rooftop = var('backfill_rooftop', false) and is_incremental() %}
{%- set this_min, this_max = date_bounds(this, 'date') if backfill_rooftop else (none, none) %}

{% if is_incremental() and not backfill_rooftop and not has_missing_summary_daily(ranges) %}
{{ nothing_to_do() }}
{% else %}
WITH
days AS (
  {{ whole_days(ranges) }}
),
batch AS (
  SELECT
    s.DUID,
    s.date,
    CAST(SUM(s.mw) / 12.0 AS DECIMAL(18, 4)) AS mwh,
    MAX(p.price) AS price,
    SUM(CAST(GREATEST(s.mw, 0) AS DOUBLE)) / 12.0 AS output_mwh,
    SUM(CAST(LEAST(s.mw, 0) AS DOUBLE)) / 12.0 AS charging_mwh,
    SUM(CAST(GREATEST(s.mw, 0) AS DOUBLE) * CAST(s.price AS DOUBLE)) / 12.0 AS revenue
  FROM {{ ref('fct_summary') }} s
  JOIN {{ ref('dim_duid') }} d ON d.DUID = s.DUID
  JOIN {{ ref('fct_region_daily') }} p ON p.REGIONID = d.Region AND p.date = s.date
  WHERE ({{ date_ranges_sql(ranges, 's.date') }}
    AND s.date IN (SELECT date FROM days))
    {%- if backfill_rooftop and this_max %}
    OR (starts_with(s.DUID, 'ROOFTOP_') AND s.date <= DATE '{{ this_max }}')
    {%- endif %}
  GROUP BY s.DUID, s.date
)

SELECT b.*
FROM batch b
{% if is_incremental() %}
LEFT JOIN (
  SELECT DUID, date FROM {{ this }}
  {% if not backfill_rooftop %}WHERE {{ date_ranges_sql(ranges, 'date') }}{% endif %}
) t ON t.DUID = b.DUID AND t.date = b.date
WHERE t.DUID IS NULL
{% endif %}
{% endif %}
