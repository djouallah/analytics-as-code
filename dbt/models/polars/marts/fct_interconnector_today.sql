-- Interconnector flows & limits (DispatchIS + monthly MMSDM archive) (Polars): exact same
-- Iceberg schema and grain as dbt/models/duckdb/marts/fct_interconnector_today.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['file', 'INTERCONNECTORID', 'SETTLEMENTDATE', 'INTERVENTION']
) }}

-- depends_on: {{ ref('processed_files') }}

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
{%- set files = polars_pending_files(['price_today', 'interconnector_monthly']) -%}

{% if files is none or files | length > 0 %}
WITH interconnector_staging AS (
  SELECT *
  FROM {{ polars_read_csv(files, csv_cols) }}
  WHERE I = 'D' AND REC = 'INTERCONNECTORRES'
)

SELECT
  INTERCONNECTORID,
  {%- for name in numeric %}
  TRY_CAST("{{ name }}" AS DOUBLE) AS "{{ name }}",
  {%- endfor %}
  EXPORTGENCONID,
  IMPORTGENCONID,
  CAST(SETTLEMENTDATE AS TIMESTAMPTZ) AS SETTLEMENTDATE,
  CAST(CAST(SETTLEMENTDATE AS TIMESTAMPTZ) AS DATE) AS DATE,
  {{ parse_filename('filename') }} AS file,
  CAST(YEAR(CAST(SETTLEMENTDATE AS TIMESTAMPTZ)) AS INT) AS YEAR
FROM interconnector_staging
{% elif not is_incremental() %}
SELECT
  CAST(NULL AS VARCHAR) AS INTERCONNECTORID,
  {%- for name in numeric %}
  CAST(NULL AS DOUBLE) AS "{{ name }}",
  {%- endfor %}
  CAST(NULL AS VARCHAR) AS EXPORTGENCONID,
  CAST(NULL AS VARCHAR) AS IMPORTGENCONID,
  CAST(NULL AS TIMESTAMPTZ) AS SETTLEMENTDATE,
  CAST(NULL AS DATE) AS DATE,
  CAST(NULL AS VARCHAR) AS file,
  CAST(NULL AS INT) AS YEAR
WHERE FALSE
{% else %}
{{ nothing_to_do() }}
{% endif %}
