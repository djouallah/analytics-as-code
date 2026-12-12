-- Business logic: NEM market rules and physical bounds.
--   * Price within AEMO's Market Price Floor (-$1,000/MWh) and Market Price Cap (CPI-indexed, < $30,000/MWh)
--   * Operational demand within physical bounds (-500 to 25,000 MW; SA1 can go slightly negative on high-rooftop days)
--   * Rooftop solar estimates are never negative
--   * NEM-wide SUM(net_interchange) across all 5 regions equals interconnector losses (small, |sum| <= 1,500 MW)

SELECT 'region_price_bounds' AS rule, REGIONID AS key_id, date, CAST(price AS DOUBLE) AS value
FROM {{ ref('fct_region') }}
WHERE date >= (SELECT MAX(date) - INTERVAL 30 DAY FROM {{ ref('fct_region') }})
  AND (price < -1000.01 OR price > 30000)

UNION ALL

SELECT 'region_daily_price_or_demand_bounds' AS rule, REGIONID AS key_id, date, CAST(price AS DOUBLE) AS value
FROM {{ ref('fct_region_daily') }}
WHERE price < -1000.01
   OR price > 30000
   OR demand < -500
   OR demand > 25000

UNION ALL

SELECT 'rooftop_negative' AS rule, REGIONID AS key_id, date, CAST(mw AS DOUBLE) AS value
FROM {{ ref('fct_rooftop') }}
WHERE mw < 0

UNION ALL

SELECT 'summary_rooftop_negative' AS rule, DUID AS key_id, date, CAST(mw AS DOUBLE) AS value
FROM {{ ref('fct_summary') }}
WHERE date >= (SELECT MAX(date) - INTERVAL 30 DAY FROM {{ ref('fct_summary') }})
  AND starts_with(DUID, 'ROOFTOP_')
  AND mw < 0

UNION ALL

SELECT 'nem_net_interchange_imbalance' AS rule, 'NEM' AS key_id, date, CAST(SUM(net_interchange) AS DOUBLE) AS value
FROM {{ ref('fct_region_daily') }}
WHERE REGIONID IN ('NSW1', 'QLD1', 'SA1', 'TAS1', 'VIC1')
GROUP BY date
HAVING COUNT(*) = 5 AND ABS(SUM(net_interchange)) > 1500
