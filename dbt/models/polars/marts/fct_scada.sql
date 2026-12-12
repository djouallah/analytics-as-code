-- Generation SCADA from the daily AEMO files (Polars): exact same Iceberg schema and grain
-- as dbt/models/duckdb/marts/fct_scada.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['file', 'DUID', 'SETTLEMENTDATE', 'INTERVENTION']
) }}

-- depends_on: {{ ref('processed_files') }}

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
{%- set files = polars_pending_files('daily') -%}

{% if files is none or files | length > 0 %}
WITH scada_staging AS (
  SELECT *
  FROM {{ polars_read_csv(files, csv_cols) }}
  WHERE I = 'D' AND UNIT = 'DUNIT' AND VERSION = '3'
)

SELECT
  UNIT,
  DUID,
  {%- for name in csv_cols if name not in not_double %}
  TRY_CAST("{{ name }}" AS DOUBLE) AS "{{ name }}",
  {%- endfor %}
  {{ parse_filename('filename') }} AS file,
  CAST(SETTLEMENTDATE AS TIMESTAMPTZ) AS SETTLEMENTDATE,
  CAST(CAST(SETTLEMENTDATE AS TIMESTAMPTZ) AS DATE) AS DATE,
  CAST(YEAR(CAST(SETTLEMENTDATE AS TIMESTAMPTZ)) AS INT) AS YEAR
FROM scada_staging
{% elif not is_incremental() %}
SELECT
  CAST(NULL AS VARCHAR) AS UNIT,
  CAST(NULL AS VARCHAR) AS DUID,
  {%- for name in csv_cols if name not in not_double %}
  CAST(NULL AS DOUBLE) AS "{{ name }}",
  {%- endfor %}
  CAST(NULL AS VARCHAR) AS file,
  CAST(NULL AS TIMESTAMPTZ) AS SETTLEMENTDATE,
  CAST(NULL AS DATE) AS DATE,
  CAST(NULL AS INT) AS YEAR
WHERE FALSE
{% else %}
{{ nothing_to_do() }}
{% endif %}
