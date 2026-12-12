-- Intraday 5-minute SCADA (Sail): exact same Iceberg schema and grain as
-- dbt/models/duckdb/marts/fct_scada_today.sql.
{%- set csv_cols = ['I', 'DISPATCH', 'UNIT_SCADA', 'xx', 'SETTLEMENTDATE', 'DUID', 'SCADAVALUE', 'LASTCHANGED'] -%}

{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    unique_key=['file', 'DUID', 'SETTLEMENTDATE'],
    pre_hook="{{ sail_stage_table('scada_today', 'scada_today', " ~ csv_cols ~ ", \"I = 'D' AND TRY_CAST(SCADAVALUE AS DOUBLE) != 0\") }}",
    post_hook="{{ sail_record_and_drop_stage() }}"
) }}

-- depends_on: {{ ref('stg_csv_archive_log') }}
-- depends_on: {{ ref('processed_files') }}

{% if sail_has_pending_files('scada_today') %}
SELECT
  DUID,
  TRY_CAST(SCADAVALUE AS DOUBLE) AS INITIALMW,
  {{ parse_filename('_fname') }} AS file,
  coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss')) AS SETTLEMENTDATE,
  coalesce(try_to_timestamp(LASTCHANGED, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(LASTCHANGED, 'yyyy-MM-dd HH:mm:ss')) AS LASTCHANGED,
  CAST(coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss')) AS DATE) AS DATE,
  CAST(YEAR(coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss'))) AS INT) AS YEAR
FROM {{ sail_stage_relation() }}
WHERE I = 'D' AND TRY_CAST(SCADAVALUE AS DOUBLE) != 0
{% else %}
{{ nothing_to_do() }}
{% endif %}
