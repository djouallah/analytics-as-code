-- Interconnector flows & limits (DispatchIS + monthly MMSDM archive) (Sail): exact same
-- Iceberg schema and grain as dbt/models/duckdb/marts/fct_interconnector_today.sql.
{%- set csv_cols = [
    'I', 'DISPATCH', 'REC', 'xx', 'SETTLEMENTDATE', 'RUNNO', 'INTERCONNECTORID',
    'DISPATCHINTERVAL', 'INTERVENTION', 'METEREDMWFLOW', 'MWFLOW', 'MWLOSSES',
    'MARGINALVALUE', 'VIOLATIONDEGREE', 'LASTCHANGED', 'EXPORTLIMIT', 'IMPORTLIMIT',
    'MARGINALLOSS', 'EXPORTGENCONID', 'IMPORTGENCONID', 'FCASEXPORTLIMIT', 'FCASIMPORTLIMIT',
    'LOCAL_PRICE_ADJUSTMENT_EXPORT', 'LOCALLY_CONSTRAINED_EXPORT',
    'LOCAL_PRICE_ADJUSTMENT_IMPORT', 'LOCALLY_CONSTRAINED_IMPORT'
] -%}
{%- set numeric = ['INTERVENTION', 'METEREDMWFLOW', 'MWFLOW', 'MWLOSSES', 'MARGINALVALUE',
    'VIOLATIONDEGREE', 'EXPORTLIMIT', 'IMPORTLIMIT', 'MARGINALLOSS'] -%}

{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    unique_key=['file', 'INTERCONNECTORID', 'SETTLEMENTDATE', 'INTERVENTION'],
    pre_hook="{{ sail_stage_table('interconnector_today', ['price_today', 'interconnector_monthly'], " ~ csv_cols ~ ", \"I = 'D' AND REC = 'INTERCONNECTORRES'\") }}",
    post_hook="{{ sail_record_and_drop_stage() }}"
) }}

-- depends_on: {{ ref('stg_csv_archive_log') }}
-- depends_on: {{ ref('processed_files') }}

{% if sail_has_pending_files(['price_today', 'interconnector_monthly']) %}
SELECT
  INTERCONNECTORID,
  {%- for name in numeric %}
  TRY_CAST(`{{ name }}` AS DOUBLE) AS `{{ name }}`,
  {%- endfor %}
  EXPORTGENCONID,
  IMPORTGENCONID,
  coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss')) AS SETTLEMENTDATE,
  CAST(coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss')) AS DATE) AS DATE,
  {{ parse_filename('_fname') }} AS file,
  CAST(YEAR(coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss'))) AS INT) AS YEAR
FROM {{ sail_stage_relation() }}
WHERE I = 'D' AND REC = 'INTERCONNECTORRES'
{% else %}
{{ nothing_to_do() }}
{% endif %}
