-- Interconnector links dimension (Polars): exact same schema and insert-only logic as
-- dbt/models/duckdb/dimensions/dim_interconnector.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['interconnector'],
    tags=['powerbi']
) }}

{%- set links_sql %}
SELECT
  INTERCONNECTORID AS interconnector,
  REGIONFROM AS from_region,
  REGIONTO AS to_region,
  DESCRIPTION AS description
FROM {{ polars_read_reference('interconnector', ['INTERCONNECTORID', 'REGIONFROM', 'REGIONTO', 'DESCRIPTION'], optional=true) }}
WHERE REGIONFROM IN (SELECT Region FROM {{ ref('dim_region') }})
  AND REGIONTO IN (SELECT Region FROM {{ ref('dim_region') }})
{%- endset %}
{%- set to_write = true %}
{%- if execute and is_incremental() and flags.WHICH in ('run', 'build', 'retry') %}
  {%- set to_write = run_query("SELECT COUNT(*) FROM (" ~ links_sql ~ ") n WHERE n.interconnector NOT IN (SELECT interconnector FROM "
                                ~ this ~ ")").rows[0][0] > 0 %}
{%- endif %}

{% if not to_write %}
{{ nothing_to_do() }}
{% else %}
SELECT n.interconnector, n.from_region, n.to_region, n.description
FROM ({{ links_sql }}) n
{% if is_incremental() %}
WHERE n.interconnector NOT IN (SELECT interconnector FROM {{ this }})
{% endif %}
{% endif %}
