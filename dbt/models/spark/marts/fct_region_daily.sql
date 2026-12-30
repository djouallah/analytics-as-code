-- Daily average price, demand and net interchange per region (Sail): exact same Iceberg
-- schema, types and logic as dbt/models/duckdb/marts/fct_region_daily.sql.
{{ config(merge_config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['REGIONID', 'date'],
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    schema='mart',
    tags=['powerbi']
)) }}

{%- set this_min, this_max = date_bounds(this, 'date') if is_incremental() else (none, none) %}
{%- set window_from = this_max - modules.datetime.timedelta(days=6) if this_max else none %}
{%- set in_window = "WHERE date >= DATE '" ~ window_from ~ "'" if window_from else "" %}
{%- set days_sql %}
SELECT REGIONID, date
FROM {{ ref('fct_region') }}
{{ in_window }}
GROUP BY REGIONID, date
HAVING COUNT(*) = 288
{%- endset %}
{%- set to_write = true %}
{%- if window_from and execute and flags.WHICH in ('run', 'build', 'retry') %}
  {%- set to_write = run_query("SELECT COUNT(*) FROM (" ~ days_sql ~ ") n WHERE NOT EXISTS (SELECT 1 FROM "
                                ~ this ~ " t WHERE t.date >= DATE '" ~ window_from
                                ~ "' AND t.REGIONID = n.REGIONID AND t.date = n.date)").rows[0][0] > 0 %}
  {%- do log("fct_region_daily: this .. " ~ this_max ~ "; looking at " ~ window_from ~ " .. open; "
             ~ ("days to write" if to_write else "nothing to write"), info=True) %}
{%- endif %}

{% if not to_write %}
{{ nothing_to_do() }}
{% else %}
SELECT
  REGIONID,
  date,
  CAST(AVG(price) AS DECIMAL(18, 4)) AS price,
  CAST(AVG(demand) AS DECIMAL(18, 4)) AS demand,
  CAST(AVG(net_interchange) AS DECIMAL(18, 4)) AS net_interchange,
  SUM(CAST(price AS DOUBLE) * CAST(demand AS DOUBLE)) AS price_demand
FROM {{ ref('fct_region') }}
{{ in_window }}
GROUP BY REGIONID, date
HAVING COUNT(*) = 288
{% endif %}
