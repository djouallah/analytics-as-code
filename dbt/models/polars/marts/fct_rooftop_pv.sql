-- Rooftop solar ROOFTOP_PV_ACTUAL (current + weekly + monthly MMSDM archive) (Polars): exact
-- same Iceberg schema and grain as dbt/models/duckdb/marts/fct_rooftop_pv.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['file', 'REGIONID', 'INTERVAL_DATETIME', 'TYPE']
) }}

-- depends_on: {{ ref('processed_files') }}

{%- set csv_cols = [
    'I', 'ROOFTOP', 'REC', 'VERSION',
    'INTERVAL_DATETIME', 'REGIONID', 'POWER',
    'col8', 'TYPE', 'col10'
] -%}
{%- set files = polars_pending_files(['rooftop_today', 'rooftop_weekly', 'rooftop_monthly']) -%}

{% if files is none or files | length > 0 %}
WITH rooftop_staging AS (
  SELECT *
  FROM {{ polars_read_csv(files, csv_cols) }}
  WHERE REC = 'ACTUAL'
),

layout AS (
  SELECT filename, bool_or(col8 = 'QI') AS qi_first
  FROM rooftop_staging
  WHERE I = 'I'
  GROUP BY filename
)

SELECT
  r.REGIONID,
  TRY_CAST(r.POWER AS DOUBLE) AS POWER,
  TRY_CAST(CASE WHEN l.qi_first THEN r.col8 ELSE r.col10 END AS DOUBLE) AS QI,
  r.TYPE,
  TRY_CAST(CASE WHEN l.qi_first THEN r.col10 ELSE r.col8 END AS TIMESTAMPTZ) AS LASTCHANGED,
  CAST(r.INTERVAL_DATETIME AS TIMESTAMPTZ) AS INTERVAL_DATETIME,
  CAST(CAST(r.INTERVAL_DATETIME AS TIMESTAMPTZ) AS DATE) AS DATE,
  {{ parse_filename('r.filename') }} AS file,
  CAST(YEAR(CAST(r.INTERVAL_DATETIME AS TIMESTAMPTZ)) AS INT) AS YEAR
FROM rooftop_staging r
JOIN layout l ON l.filename = r.filename
WHERE r.I = 'D'
{% elif not is_incremental() %}
SELECT
  CAST(NULL AS VARCHAR) AS REGIONID,
  CAST(NULL AS DOUBLE) AS POWER,
  CAST(NULL AS DOUBLE) AS QI,
  CAST(NULL AS VARCHAR) AS TYPE,
  CAST(NULL AS TIMESTAMPTZ) AS LASTCHANGED,
  CAST(NULL AS TIMESTAMPTZ) AS INTERVAL_DATETIME,
  CAST(NULL AS DATE) AS DATE,
  CAST(NULL AS VARCHAR) AS file,
  CAST(NULL AS INT) AS YEAR
WHERE FALSE
{% else %}
{{ nothing_to_do() }}
{% endif %}
