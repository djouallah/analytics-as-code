-- Business logic: energy sign, accounting, and unit-scale invariants.
--   * output_mwh is non-negative, charging_mwh is non-positive
--   * net mwh equals output_mwh + charging_mwh (within DECIMAL(18, 4) rounding)
--   * No single unit or regional rooftop estimate exceeds 5,000 MW (catches kW/MW scale bugs;
--     largest single NEM unit is ~750 MW, peak regional rooftop is ~5,000 MW — allow 15,000 MW
--     for ROOFTOP_* as solar grows, 2,000 MW for individual generators)

SELECT 'daily_sign_or_net' AS rule, DUID, date, CAST(mwh AS DOUBLE) AS value
FROM {{ ref('fct_summary_daily') }}
WHERE output_mwh < 0
   OR charging_mwh > 0
   OR ABS(mwh - (output_mwh + charging_mwh)) > 0.001

UNION ALL

SELECT 'summary_mw_scale' AS rule, DUID, date, CAST(mw AS DOUBLE) AS value
FROM {{ ref('fct_summary') }}
WHERE date >= (SELECT MAX(date) - INTERVAL 30 DAY FROM {{ ref('fct_summary') }})
  AND ((starts_with(DUID, 'ROOFTOP_') AND (mw < 0 OR mw > 15000))
    OR (NOT starts_with(DUID, 'ROOFTOP_') AND ABS(mw) > 2000))
