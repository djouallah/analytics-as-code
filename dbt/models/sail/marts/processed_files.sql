-- Same landing.processed_files watermark table as the DuckDB model: (model, csv_filename,
-- processed_at). Both DuckDB and Sail fact post-hooks append here, so switching engines never
-- re-reads files the other engine already loaded.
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
  CAST(NULL AS STRING) AS model,
  CAST(NULL AS STRING) AS csv_filename,
  CAST(NULL AS TIMESTAMP) AS processed_at
WHERE FALSE
{%- if execute %}
{%- for name in facts %}
{%- set rel = adapter.get_relation(database=this.database, schema=this.schema, identifier=name) %}
{%- if rel %}
UNION ALL
SELECT '{{ name }}', file, current_timestamp()
FROM (SELECT DISTINCT file FROM {{ rel }}) t
{%- endif %}
{%- endfor %}
{%- endif %}
{% endif %}
