{#-- The durable archive log (`Files/csv_archive_log.parquet`), written by ingestion/ingest.py
     and read directly by both engines without a materialized Iceberg table. --#}
{% macro archive_log() -%}
  {%- if target.type in ('spark', 'fabricspark') -%}
    global_temp.csv_archive_log
  {%- else -%}
    read_parquet('{{ get_root_path() }}/csv_archive_log.parquet')
  {%- endif -%}
{%- endmacro %}
