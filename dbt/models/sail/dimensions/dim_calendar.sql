-- Calendar dimension (Sail): exact same schema and range (2018-03-06 to current_date + 2 years)
-- as dbt/models/duckdb/dimensions/dim_calendar.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='append'
) }}

{%- set cal_min, cal_max = date_bounds(this, 'date') if is_incremental() else (none, none) %}
{%- set horizon = run_query("SELECT CAST(add_months(current_date(), 24) AS STRING)").rows[0][0] if cal_max else none %}
{%- set horizon_date = modules.datetime.datetime.strptime(horizon[:10], '%Y-%m-%d').date() if horizon else none %}

{% if cal_max and horizon_date and cal_max >= horizon_date %}
{{ nothing_to_do() }}
{% else %}
SELECT
  CAST(date AS DATE) AS date,
  CAST(year(date) AS INT) AS year,
  CAST(month(date) AS INT) AS month
FROM (
  SELECT explode(sequence(
    DATE '2018-03-06',
    add_months(current_date(), 24),
    INTERVAL 1 DAY
  )) AS date
) t
{% if is_incremental() %}
WHERE date NOT IN (SELECT date FROM {{ this }})
{% endif %}
{% endif %}
