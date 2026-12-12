-- Shared landing.processed_files watermark table (Polars): exact same schema as DuckDB/Spark.
-- Incremental runs send nothing here; dbt/runners/run_polars.py appends completed landing batches.
{{ config(
    materialized='incremental',
    incremental_strategy='append',
    schema='landing'
) }}

{%- set facts = ['fct_scada', 'fct_price', 'fct_scada_today', 'fct_price_today',
                 'fct_regionsum_today', 'fct_interconnector_today', 'fct_rooftop_pv'] %}

{% if is_incremental() %}
{{ nothing_to_do() }}
{% else %}
SELECT
  CAST(NULL AS VARCHAR) AS model,
  CAST(NULL AS VARCHAR) AS csv_filename,
  CAST(NULL AS TIMESTAMPTZ) AS processed_at
WHERE FALSE
{%- if execute %}
{%- for name in facts %}
{%- set rel = adapter.get_relation(database=this.database, schema=this.schema, identifier=name) %}
{%- if rel %}
UNION ALL
SELECT '{{ name }}', file, CAST(CURRENT_TIMESTAMP AS TIMESTAMPTZ)
FROM (SELECT DISTINCT file FROM {{ rel }}) t
{%- endif %}
{%- endfor %}
{%- endif %}
{% endif %}
