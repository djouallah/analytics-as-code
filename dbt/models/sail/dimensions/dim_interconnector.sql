-- Interconnector links dimension (Sail): exact same schema and logic as
-- dbt/models/duckdb/dimensions/dim_interconnector.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['interconnector'],
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    tags=['powerbi']
) }}

-- depends_on: {{ ref('stg_csv_archive_log') }}

{%- if execute and flags.WHICH in ('run', 'build', 'retry') %}
  {%- do run_query(sail_register_reference_view('sail_interconnector_ref', 'interconnector',
        columns=['INTERCONNECTORID', 'REGIONFROM', 'REGIONTO', 'DESCRIPTION'], optional=true)) %}
{%- endif %}

{%- set links_sql %}
SELECT
  INTERCONNECTORID AS interconnector,
  REGIONFROM AS from_region,
  REGIONTO AS to_region,
  DESCRIPTION AS description
FROM sail_interconnector_ref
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
{{ links_sql }}
{% endif %}
