-- Business logic: daily unit energy and revenue (fct_summary_daily) must reconcile to the
-- 5-minute intervals (fct_summary) for settled whole days (1 interval = 1/12 hour).
-- Scoped to the newest 30 days in fct_summary_daily so Iceberg prunes fct_summary data files.

WITH
window_start AS (
  SELECT MAX(date) - INTERVAL 30 DAY AS d FROM {{ ref('fct_summary_daily') }}
),
daily AS (
  SELECT DUID, date, mwh, output_mwh, charging_mwh, revenue
  FROM {{ ref('fct_summary_daily') }}
  WHERE date >= (SELECT d FROM window_start)
),
from_5min AS (
  SELECT
    DUID,
    date,
    SUM(mw) / 12.0 AS mwh,
    SUM(CAST(GREATEST(mw, 0) AS DOUBLE)) / 12.0 AS output_mwh,
    SUM(CAST(LEAST(mw, 0) AS DOUBLE)) / 12.0 AS charging_mwh,
    SUM(CAST(GREATEST(mw, 0) AS DOUBLE) * price) / 12.0 AS revenue
  FROM {{ ref('fct_summary') }}
  WHERE date >= (SELECT d FROM window_start)
    AND date IN (SELECT DISTINCT date FROM daily)
  GROUP BY DUID, date
)

SELECT
  d.DUID,
  d.date,
  d.mwh AS daily_mwh,
  s.mwh AS expected_mwh,
  d.output_mwh AS daily_output_mwh,
  s.output_mwh AS expected_output_mwh,
  d.charging_mwh AS daily_charging_mwh,
  s.charging_mwh AS expected_charging_mwh,
  d.revenue AS daily_revenue,
  s.revenue AS expected_revenue
FROM daily d
JOIN from_5min s ON s.DUID = d.DUID AND s.date = d.date
WHERE ABS(d.mwh - s.mwh) > 0.01
   OR ABS(d.output_mwh - s.output_mwh) > 0.01
   OR ABS(d.charging_mwh - s.charging_mwh) > 0.01
   OR ABS(d.revenue - s.revenue) > GREATEST(1.0, ABS(s.revenue) * 1e-6)
