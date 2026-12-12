-- Business logic: month x hour-of-day aggregates must reconcile to daily aggregates and
-- dim_month for every whole month held:
--   * SUM(fct_summary_hourly.mwh) across 24 hours = SUM(fct_summary_daily.output_mwh) per (DUID, month)
--   * SUM(fct_region_hourly.intervals) = dim_month.days * 288 per (REGIONID, month)
--   * interval-weighted average price in fct_region_hourly = AVG(fct_region_daily.price) per (REGIONID, month)

WITH
summary_h AS (
  SELECT DUID, month, SUM(mwh) AS hourly_mwh
  FROM {{ ref('fct_summary_hourly') }}
  GROUP BY DUID, month
),
summary_d AS (
  SELECT
    d.DUID,
    CAST(date_trunc('month', d.date) AS DATE) AS month,
    SUM(d.output_mwh) AS daily_output_mwh
  FROM {{ ref('fct_summary_daily') }} d
  WHERE CAST(date_trunc('month', d.date) AS DATE) IN (SELECT DISTINCT month FROM summary_h)
  GROUP BY d.DUID, CAST(date_trunc('month', d.date) AS DATE)
  HAVING SUM(d.output_mwh) > 0
),
region_h AS (
  SELECT
    h.REGIONID,
    h.month,
    SUM(h.intervals) AS total_intervals,
    SUM(h.price * h.intervals) / SUM(h.intervals) AS weighted_price,
    MAX(m.days) * 288 AS expected_intervals
  FROM {{ ref('fct_region_hourly') }} h
  JOIN {{ ref('dim_month') }} m ON m.month = h.month
  GROUP BY h.REGIONID, h.month
),
region_d AS (
  SELECT
    REGIONID,
    CAST(date_trunc('month', date) AS DATE) AS month,
    AVG(price) AS daily_avg_price
  FROM {{ ref('fct_region_daily') }}
  WHERE CAST(date_trunc('month', date) AS DATE) IN (SELECT DISTINCT month FROM region_h)
  GROUP BY REGIONID, CAST(date_trunc('month', date) AS DATE)
)

SELECT
  'summary_hourly_vs_daily' AS rule,
  COALESCE(h.DUID, d.DUID) AS key_id,
  COALESCE(h.month, d.month) AS month,
  COALESCE(h.hourly_mwh, 0) AS actual,
  COALESCE(d.daily_output_mwh, 0) AS expected
FROM summary_h h
FULL OUTER JOIN summary_d d ON d.DUID = h.DUID AND d.month = h.month
WHERE ABS(COALESCE(h.hourly_mwh, 0) - COALESCE(d.daily_output_mwh, 0)) > 0.05

UNION ALL

SELECT
  'region_hourly_intervals' AS rule,
  REGIONID AS key_id,
  month,
  CAST(total_intervals AS DOUBLE) AS actual,
  CAST(expected_intervals AS DOUBLE) AS expected
FROM region_h
WHERE total_intervals <> expected_intervals

UNION ALL

SELECT
  'region_hourly_vs_daily_price' AS rule,
  h.REGIONID AS key_id,
  h.month,
  CAST(h.weighted_price AS DOUBLE) AS actual,
  CAST(d.daily_avg_price AS DOUBLE) AS expected
FROM region_h h
JOIN region_d d ON d.REGIONID = h.REGIONID AND d.month = h.month
WHERE ABS(h.weighted_price - d.daily_avg_price) > 0.05
