-- Business logic: fct_region_daily must equal the 288-interval plain average of fct_region
-- for price, demand and net_interchange (scoped to the newest 30 days in fct_region_daily).

WITH
window_start AS (
  SELECT MAX(date) - INTERVAL 30 DAY AS d FROM {{ ref('fct_region_daily') }}
),
daily AS (
  SELECT REGIONID, date, price, demand, net_interchange
  FROM {{ ref('fct_region_daily') }}
  WHERE date >= (SELECT d FROM window_start)
),
from_5min AS (
  SELECT
    REGIONID,
    date,
    COUNT(*) AS intervals,
    AVG(price) AS price,
    AVG(demand) AS demand,
    AVG(net_interchange) AS net_interchange
  FROM {{ ref('fct_region') }}
  WHERE date >= (SELECT d FROM window_start)
    AND date IN (SELECT DISTINCT date FROM daily)
  GROUP BY REGIONID, date
)

SELECT
  d.REGIONID,
  d.date,
  r.intervals,
  d.price AS daily_price,
  r.price AS expected_price,
  d.demand AS daily_demand,
  r.demand AS expected_demand,
  d.net_interchange AS daily_ni,
  r.net_interchange AS expected_ni
FROM daily d
JOIN from_5min r ON r.REGIONID = d.REGIONID AND r.date = d.date
WHERE r.intervals <> 288
   OR ABS(d.price - r.price) > 0.01
   OR ABS(d.demand - r.demand) > 0.01
   OR ABS(d.net_interchange - r.net_interchange) > 0.01
