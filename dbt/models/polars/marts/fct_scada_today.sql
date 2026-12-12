-- Intraday 5-minute SCADA (Polars): exact same Iceberg schema and grain as
-- dbt/models/duckdb/marts/fct_scada_today.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['file', 'DUID', 'SETTLEMENTDATE']
) }}

-- depends_on: {{ ref('processed_files') }}

{%- set csv_cols = ['I', 'DISPATCH', 'UNIT_SCADA', 'xx', 'SETTLEMENTDATE', 'DUID', 'SCADAVALUE', 'LASTCHANGED'] -%}
{%- set files = polars_pending_files('scada_today') -%}

{% if files is none or files | length > 0 %}
WITH scada_staging AS (
  SELECT *
  FROM {{ polars_read_csv(files, csv_cols) }}
  WHERE I = 'D' AND TRY_CAST(SCADAVALUE AS DOUBLE) <> 0
)

SELECT
  DUID,
  TRY_CAST(SCADAVALUE AS DOUBLE) AS INITIALMW,
  {{ parse_filename('filename') }} AS file,
  CAST(SETTLEMENTDATE AS TIMESTAMPTZ) AS SETTLEMENTDATE,
  CAST(LASTCHANGED AS TIMESTAMPTZ) AS LASTCHANGED,
  CAST(CAST(SETTLEMENTDATE AS TIMESTAMPTZ) AS DATE) AS DATE,
  CAST(YEAR(CAST(SETTLEMENTDATE AS TIMESTAMPTZ)) AS INT) AS YEAR
FROM scada_staging
{% elif not is_incremental() %}
SELECT
  CAST(NULL AS VARCHAR) AS DUID,
  CAST(NULL AS DOUBLE) AS INITIALMW,
  CAST(NULL AS VARCHAR) AS file,
  CAST(NULL AS TIMESTAMPTZ) AS SETTLEMENTDATE,
  CAST(NULL AS TIMESTAMPTZ) AS LASTCHANGED,
  CAST(NULL AS DATE) AS DATE,
  CAST(NULL AS INT) AS YEAR
WHERE FALSE
{% else %}
{{ nothing_to_do() }}
{% endif %}
