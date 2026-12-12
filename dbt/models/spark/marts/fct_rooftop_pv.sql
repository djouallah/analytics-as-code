-- Rooftop solar ROOFTOP_PV_ACTUAL (current + weekly + monthly MMSDM archive) (Sail): exact
-- same Iceberg schema and grain as dbt/models/duckdb/marts/fct_rooftop_pv.sql. Keeps I rows in the
-- stage so each file's QI/LASTCHANGED column order (swapped from 2024-08) is detected per file.
{%- set csv_cols = [
    'I', 'ROOFTOP', 'REC', 'VERSION',
    'INTERVAL_DATETIME', 'REGIONID', 'POWER',
    'col8', 'TYPE', 'col10'
] -%}

{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    unique_key=['file', 'REGIONID', 'INTERVAL_DATETIME', 'TYPE'],
    pre_hook="{{ sail_stage_table('rooftop_pv', ['rooftop_today', 'rooftop_weekly', 'rooftop_monthly'], " ~ csv_cols ~ ", \"REC = 'ACTUAL'\") }}",
    post_hook="{{ sail_record_and_drop_stage() }}"
) }}

-- depends_on: {{ ref('stg_csv_archive_log') }}
-- depends_on: {{ ref('processed_files') }}

{% if sail_has_pending_files(['rooftop_today', 'rooftop_weekly', 'rooftop_monthly']) %}
WITH layout AS (
  SELECT _fname, bool_or(col8 = 'QI') AS qi_first
  FROM {{ sail_stage_relation() }}
  WHERE I = 'I' AND REC = 'ACTUAL'
  GROUP BY _fname
)

SELECT
  r.REGIONID,
  TRY_CAST(r.POWER AS DOUBLE) AS POWER,
  TRY_CAST(CASE WHEN l.qi_first THEN r.col8 ELSE r.col10 END AS DOUBLE) AS QI,
  r.TYPE,
  coalesce(
    try_to_timestamp(CASE WHEN l.qi_first THEN r.col10 ELSE r.col8 END, 'yyyy/MM/dd HH:mm:ss'),
    try_to_timestamp(CASE WHEN l.qi_first THEN r.col10 ELSE r.col8 END, 'yyyy-MM-dd HH:mm:ss')
  ) AS LASTCHANGED,
  coalesce(
    try_to_timestamp(r.INTERVAL_DATETIME, 'yyyy/MM/dd HH:mm:ss'),
    try_to_timestamp(r.INTERVAL_DATETIME, 'yyyy-MM-dd HH:mm:ss')
  ) AS INTERVAL_DATETIME,
  CAST(coalesce(
    try_to_timestamp(r.INTERVAL_DATETIME, 'yyyy/MM/dd HH:mm:ss'),
    try_to_timestamp(r.INTERVAL_DATETIME, 'yyyy-MM-dd HH:mm:ss')
  ) AS DATE) AS DATE,
  {{ parse_filename('r._fname') }} AS file,
  CAST(YEAR(coalesce(
    try_to_timestamp(r.INTERVAL_DATETIME, 'yyyy/MM/dd HH:mm:ss'),
    try_to_timestamp(r.INTERVAL_DATETIME, 'yyyy-MM-dd HH:mm:ss')
  )) AS INT) AS YEAR
FROM {{ sail_stage_relation() }} r
JOIN layout l ON l._fname = r._fname
WHERE r.I = 'D' AND r.REC = 'ACTUAL'
{% else %}
{{ nothing_to_do() }}
{% endif %}
