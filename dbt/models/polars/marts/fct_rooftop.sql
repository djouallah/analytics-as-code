-- Rooftop solar per region and half hour with half-hour average price (Polars): exact same
-- Iceberg schema, types and insert-only semantics as dbt/models/duckdb/marts/fct_rooftop.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['REGIONID', 'date', 'time'],
    schema='mart',
    tags=['powerbi']
) }}

WITH
half_hours AS (
  SELECT REGIONID, INTERVAL_DATETIME, MAX(DATE) AS date, arg_max(POWER, LASTCHANGED) AS mw
  FROM {{ ref('fct_rooftop_pv') }}
  WHERE TYPE = 'MEASUREMENT' AND POWER IS NOT NULL AND QI > 0
    AND REGIONID IN ('NSW1', 'QLD1', 'SA1', 'TAS1', 'VIC1')
    AND DATE >= (SELECT MIN(date) FROM {{ ref('dim_calendar') }})
  GROUP BY REGIONID, INTERVAL_DATETIME
),
region_mins AS (
  SELECT
    REGIONID,
    price,
    CAST(EXTRACT(EPOCH FROM CAST(date AS TIMESTAMPTZ)) AS BIGINT) AS day_epoch,
    (time // 100) * 60 + time % 100 AS mins
  FROM {{ ref('fct_region') }}
),
prices AS (
  SELECT
    REGIONID,
    day_epoch + (mins + ((30 - (mins % 30)) % 30)) * 60 AS half_hour_epoch,
    AVG(price) AS price,
    COUNT(*) AS intervals
  FROM region_mins
  GROUP BY REGIONID, day_epoch + (mins + ((30 - (mins % 30)) % 30)) * 60
),
batch AS (
  SELECT
    h.REGIONID,
    h.date,
    CAST(strftime(h.INTERVAL_DATETIME, '%H%M') AS INT) AS time,
    CAST(h.mw AS DECIMAL(18, 4)) AS mw,
    CAST(p.price AS DECIMAL(18, 4)) AS price
  FROM half_hours h
  JOIN prices p
    ON p.REGIONID = h.REGIONID
   AND p.half_hour_epoch = CAST(EXTRACT(EPOCH FROM h.INTERVAL_DATETIME) AS BIGINT)
   AND p.intervals = 6
  WHERE h.mw IS NOT NULL
)

SELECT b.*
FROM batch b
{% if is_incremental() %}
LEFT JOIN (SELECT REGIONID, date, time FROM {{ this }}) t
  ON t.REGIONID = b.REGIONID AND t.date = b.date AND t.time = b.time
WHERE t.REGIONID IS NULL
{% endif %}
