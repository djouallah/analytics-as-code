-- Materialization of the durable archive log parquet (Files/csv_archive_log.parquet) into
-- landing.stg_csv_archive_log on the Sail target. File downloading itself stays an independent
-- DuckDB task (or pre-landed archive); this model appends any rows present in the parquet log
-- that are not yet in the Iceberg table so downstream ref('stg_csv_archive_log') works both
-- standalone and after the DuckDB download step.
{{ config(
    materialized='incremental',
    incremental_strategy='append',
    schema='landing'
) }}

{%- set has_delta = true %}
{%- if execute and is_incremental() and flags.WHICH in ('run', 'build', 'retry') %}
  {%- set res = run_query(
      "SELECT COUNT(*) FROM global_temp.csv_archive_log l "
      ~ "WHERE l.csv_filename IS NOT NULL AND NOT EXISTS ("
      ~ "SELECT 1 FROM " ~ this ~ " t "
      ~ "WHERE t.source_type = l.source_type "
      ~ "AND t.source_filename = l.source_filename "
      ~ "AND t.csv_filename = l.csv_filename)"
  ) -%}
  {%- set has_delta = res and res.rows[0][0] > 0 -%}
{%- endif %}

{% if not has_delta %}
{{ nothing_to_do() }}
{% else %}
SELECT
  l.source_type,
  l.source_filename,
  l.archive_path,
  CAST(l.archived_at AS TIMESTAMP) AS archived_at,
  CAST(l.row_count AS BIGINT) AS row_count,
  l.source_url,
  l.etag,
  l.csv_filename
FROM global_temp.csv_archive_log l
WHERE l.csv_filename IS NOT NULL
{%- if is_incremental() %}
  AND NOT EXISTS (
    SELECT 1 FROM {{ this }} t
    WHERE t.source_type = l.source_type
      AND t.source_filename = l.source_filename
      AND t.csv_filename = l.csv_filename
  )
{%- endif %}
{% endif %}
