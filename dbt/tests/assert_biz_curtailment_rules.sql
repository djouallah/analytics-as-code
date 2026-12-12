-- Business logic: curtailment physics, semi-scheduled scope, and regional rollup.
--   * 0 <= curtailed_mwh <= available_mwh in both fct_curtailment and fct_curtailment_region
--   * Recent fct_curtailment units must be Semi-Scheduled in dim_duid
--   * fct_curtailment_region (source = 'farms') must equal SUM(fct_curtailment) by region/date/fuel
--   * source = 'aemo' must only appear strictly after the newest 'farms' date

WITH
farms_rollup AS (
  SELECT
    d.Region AS REGIONID,
    c.date,
    d.FuelSourceDescriptor AS fuel,
    SUM(c.curtailed_mwh) AS curtailed_mwh,
    SUM(c.available_mwh) AS available_mwh
  FROM {{ ref('fct_curtailment') }} c
  JOIN {{ ref('dim_duid') }} d ON d.DUID = c.DUID
  WHERE d.FuelSourceDescriptor IN ('Wind', 'Solar')
  GROUP BY d.Region, c.date, d.FuelSourceDescriptor
),
max_farms_date AS (
  SELECT MAX(date) AS d FROM {{ ref('fct_curtailment_region') }} WHERE source = 'farms'
)

SELECT 'unit_curtailment_bounds' AS rule, DUID AS key_id, date, CAST(curtailed_mwh AS DOUBLE) AS value
FROM {{ ref('fct_curtailment') }}
WHERE curtailed_mwh < 0
   OR available_mwh <= 0
   OR curtailed_mwh > available_mwh + 0.001

UNION ALL

SELECT 'region_curtailment_bounds' AS rule, REGIONID || ':' || fuel AS key_id, date, CAST(curtailed_mwh AS DOUBLE) AS value
FROM {{ ref('fct_curtailment_region') }}
WHERE curtailed_mwh < 0
   OR available_mwh < 0
   OR curtailed_mwh > available_mwh + 0.001

UNION ALL

SELECT 'non_semi_scheduled_unit' AS rule, c.DUID AS key_id, c.date, CAST(c.curtailed_mwh AS DOUBLE) AS value
FROM {{ ref('fct_curtailment') }} c
LEFT JOIN {{ ref('dim_duid') }} d ON d.DUID = c.DUID
WHERE c.date >= CURRENT_DATE - INTERVAL 30 DAY
  AND COALESCE(d.Classification, '') <> 'Semi-Scheduled'

UNION ALL

SELECT 'farms_rollup_mismatch' AS rule,
  COALESCE(r.REGIONID, f.REGIONID) || ':' || COALESCE(r.fuel, f.fuel) AS key_id,
  COALESCE(r.date, f.date) AS date,
  CAST(COALESCE(r.curtailed_mwh, 0) - COALESCE(f.curtailed_mwh, 0) AS DOUBLE) AS value
FROM (SELECT * FROM {{ ref('fct_curtailment_region') }} WHERE source = 'farms') r
FULL OUTER JOIN farms_rollup f
  ON f.REGIONID = r.REGIONID AND f.date = r.date AND f.fuel = r.fuel
WHERE ABS(COALESCE(r.curtailed_mwh, 0) - COALESCE(f.curtailed_mwh, 0)) > 0.05
   OR ABS(COALESCE(r.available_mwh, 0) - COALESCE(f.available_mwh, 0)) > 0.05

UNION ALL

SELECT 'aemo_overlaps_farms' AS rule, REGIONID || ':' || fuel AS key_id, date, CAST(curtailed_mwh AS DOUBLE) AS value
FROM {{ ref('fct_curtailment_region') }}
WHERE source = 'aemo'
  AND (SELECT d FROM max_farms_date) IS NOT NULL
  AND date <= (SELECT d FROM max_farms_date)
