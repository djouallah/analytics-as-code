-- Generation SCADA from the daily AEMO files (Sail): exact same Iceberg schema and grain as
-- dbt/models/duckdb/marts/fct_scada.sql.
{%- set csv_cols = [
    'I', 'UNIT', 'XX', 'VERSION',
    'SETTLEMENTDATE', 'RUNNO', 'DUID', 'INTERVENTION',
    'DISPATCHMODE', 'AGCSTATUS', 'INITIALMW', 'TOTALCLEARED',
    'RAMPDOWNRATE', 'RAMPUPRATE', 'LOWER5MIN', 'LOWER60SEC',
    'LOWER6SEC', 'RAISE5MIN', 'RAISE60SEC', 'RAISE6SEC',
    'MARGINAL5MINVALUE', 'MARGINAL60SECVALUE', 'MARGINAL6SECVALUE', 'MARGINALVALUE',
    'VIOLATION5MINDEGREE', 'VIOLATION60SECDEGREE', 'VIOLATION6SECDEGREE', 'VIOLATIONDEGREE',
    'LOWERREG', 'RAISEREG', 'AVAILABILITY', 'RAISE6SECFLAGS',
    'RAISE60SECFLAGS', 'RAISE5MINFLAGS', 'RAISEREGFLAGS', 'LOWER6SECFLAGS',
    'LOWER60SECFLAGS', 'LOWER5MINFLAGS', 'LOWERREGFLAGS', 'RAISEREGAVAILABILITY',
    'RAISEREGENABLEMENTMAX', 'RAISEREGENABLEMENTMIN', 'LOWERREGAVAILABILITY', 'LOWERREGENABLEMENTMAX',
    'LOWERREGENABLEMENTMIN', 'RAISE6SECACTUALAVAILABILITY', 'RAISE60SECACTUALAVAILABILITY', 'RAISE5MINACTUALAVAILABILITY',
    'RAISEREGACTUALAVAILABILITY', 'LOWER6SECACTUALAVAILABILITY', 'LOWER60SECACTUALAVAILABILITY', 'LOWER5MINACTUALAVAILABILITY',
    'LOWERREGACTUALAVAILABILITY'
] -%}
{%- set not_double = ['I', 'UNIT', 'XX', 'SETTLEMENTDATE', 'DUID'] -%}

{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    unique_key=['file', 'DUID', 'SETTLEMENTDATE', 'INTERVENTION'],
    pre_hook="{{ sail_stage_table('scada', 'daily', " ~ csv_cols ~ ", \"I = 'D' AND UNIT = 'DUNIT' AND VERSION = '3'\") }}",
    post_hook="{{ sail_record_and_drop_stage() }}"
) }}

-- depends_on: {{ ref('stg_csv_archive_log') }}
-- depends_on: {{ ref('processed_files') }}

{% if sail_has_pending_files('daily') %}
SELECT
  UNIT,
  DUID,
  {%- for name in csv_cols if name not in not_double %}
  TRY_CAST(`{{ name }}` AS DOUBLE) AS `{{ name }}`,
  {%- endfor %}
  {{ parse_filename('_fname') }} AS file,
  coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss')) AS SETTLEMENTDATE,
  CAST(coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss')) AS DATE) AS DATE,
  CAST(YEAR(coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss'))) AS INT) AS YEAR
FROM {{ sail_stage_relation() }}
WHERE I = 'D' AND UNIT = 'DUNIT' AND VERSION = '3'
{% else %}
{{ nothing_to_do() }}
{% endif %}
