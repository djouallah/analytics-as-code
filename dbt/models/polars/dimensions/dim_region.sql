-- Regions dimension (Polars): exact same schema and insert-only logic as
-- dbt/models/duckdb/dimensions/dim_region.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['Region'],
    tags=['powerbi']
) }}

{%- set regions_sql %}
SELECT Region, MAX(State) AS State
FROM {{ ref('dim_duid') }}
WHERE Region IS NOT NULL
GROUP BY Region
{%- endset %}
{%- set to_write = true %}
{%- if execute and is_incremental() and flags.WHICH in ('run', 'build', 'retry') %}
  {%- set to_write = run_query("SELECT COUNT(*) FROM (" ~ regions_sql ~ ") n WHERE n.Region NOT IN (SELECT Region FROM "
                                ~ this ~ ")").rows[0][0] > 0 %}
{%- endif %}

{% if not to_write %}
{{ nothing_to_do() }}
{% else %}
SELECT n.Region, n.State
FROM ({{ regions_sql }}) n
{% if is_incremental() %}
WHERE n.Region NOT IN (SELECT Region FROM {{ this }})
{% endif %}
{% endif %}
