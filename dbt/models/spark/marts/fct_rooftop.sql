-- Rooftop solar per region and half hour with half-hour average price (Sail): exact same
-- Iceberg schema, types and logic as dbt/models/duckdb/marts/fct_rooftop.sql.
{{ config(merge_config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['REGIONID', 'date', 'time'],
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    schema='mart',
    tags=['powerbi']
)) }}

WITH
half_hours AS (
  SELECT REGIONID, INTERVAL_DATETIME, MAX(DATE) AS date, max_by(POWER, LASTCHANGED) AS mw
  FROM {{ ref('fct_rooftop_pv') }}
  WHERE TYPE = 'MEASUREMENT' AND POWER IS NOT NULL AND QI > 0
    AND REGIONID IN ('NSW1', 'QLD1', 'SA1', 'TAS1', 'VIC1')
    AND DATE >= (SELECT MIN(date) FROM {{ ref('dim_calendar') }})
  GROUP BY REGIONID, INTERVAL_DATETIME
),
-- The half hour a 5-minute interval belongs to is the one it ends in: 14:05 to 14:30 are
-- the six intervals of the half hour ending 14:30. Computed in UTC epoch seconds to avoid
-- DataFusion timestamp sort-merge join issues and interval dialect differences.
region_mins AS (
  SELECT
    REGIONID,
    price,
    unix_timestamp(CAST(date AS TIMESTAMP)) AS day_epoch,
    CAST(time DIV 100 AS INT) * 60 + CAST(time % 100 AS INT) AS mins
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
)

SELECT
  h.REGIONID,
  h.date,
  CAST(date_format(h.INTERVAL_DATETIME, 'HHmm') AS INT) AS time,
  CAST(h.mw AS DECIMAL(18, 4)) AS mw,
  CAST(p.price AS DECIMAL(18, 4)) AS price
FROM half_hours h
JOIN prices p
  ON p.REGIONID = h.REGIONID
 AND p.half_hour_epoch = CAST(h.INTERVAL_DATETIME AS BIGINT)
 AND p.intervals = 6
WHERE h.mw IS NOT NULL
