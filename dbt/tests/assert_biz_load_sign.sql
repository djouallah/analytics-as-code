-- Business logic: a unit registered to consume (dim_duid.IsLoad: pumps, data centres, batteries'
-- charging side before 2024) never counts as generation.
--   * its MW in fct_summary is negative (newest 30 days, so that Iceberg prunes the data files)
--   * its days in fct_summary_daily have no output and no revenue, over all of the history
--   * fct_summary_hourly, which holds output alone, has no row of it

SELECT 'summary_positive_load' AS rule, s.DUID, s.date, CAST(s.mw AS DOUBLE) AS value
FROM {{ ref('fct_summary') }} s
JOIN {{ ref('dim_duid') }} d ON d.DUID = s.DUID
WHERE d.IsLoad
  AND s.mw > 0
  AND s.date >= (SELECT MAX(date) - INTERVAL 30 DAY FROM {{ ref('fct_summary') }})

UNION ALL

SELECT 'daily_load_with_output' AS rule, s.DUID, s.date, CAST(s.output_mwh AS DOUBLE) AS value
FROM {{ ref('fct_summary_daily') }} s
JOIN {{ ref('dim_duid') }} d ON d.DUID = s.DUID
WHERE d.IsLoad
  AND (s.output_mwh <> 0 OR s.revenue <> 0)

UNION ALL

SELECT 'hourly_load' AS rule, s.DUID, s.month AS date, CAST(s.mwh AS DOUBLE) AS value
FROM {{ ref('fct_summary_hourly') }} s
JOIN {{ ref('dim_duid') }} d ON d.DUID = s.DUID
WHERE d.IsLoad
