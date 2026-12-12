-- Calendar dimension (Polars): exact same schema and range (2018-03-06 to current_date + 2 years)
-- as dbt/models/duckdb/dimensions/dim_calendar.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='append'
) }}

{%- set cal_min, cal_max = date_bounds(this, 'date') if is_incremental() else (none, none) %}
{%- set horizon_val = run_query("SELECT CAST(CURRENT_DATE + INTERVAL 2 YEAR AS VARCHAR)").rows[0][0] if cal_max else none %}
{%- set horizon = modules.datetime.datetime.strptime((horizon_val | string)[:10], '%Y-%m-%d').date() if horizon_val else none %}

{% if cal_max and horizon and cal_max >= horizon %}
{{ nothing_to_do() }}
{% else %}
SELECT
  CAST(date AS DATE) AS date,
  CAST(EXTRACT(year FROM date) AS INT) AS year,
  CAST(EXTRACT(month FROM date) AS INT) AS month
FROM (
  SELECT unnest(generate_series(
    CAST('2018-03-06' AS DATE),
    CAST(CURRENT_DATE + INTERVAL 2 YEAR AS DATE),
    INTERVAL 1 DAY
  )) AS date
) t
{% if is_incremental() %}
WHERE CAST(date AS DATE) NOT IN (SELECT date FROM {{ this }})
{% endif %}
{% endif %}
