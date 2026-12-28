-- Business logic: dim_duid classification, storage, rooftop, capacity, and emissions rules.
--   * Storage = true iff FuelSourceDescriptor = 'Grid', and batteries are never Renewable = true
--   * Five ROOFTOP_<region> units exist for the 5 NEM regions with Renewable = true, Storage = false,
--     no registered capacity, no classification, and Owner = 'Rooftop solar (AEMO estimate)'
--   * Capacities and CO2eFactor are never negative
--   * A battery is storage whatever fuel AEMO's list gives it, and a load has no generating capacity

WITH expected_rooftop AS (
  SELECT unnest(['ROOFTOP_NSW1', 'ROOFTOP_QLD1', 'ROOFTOP_SA1', 'ROOFTOP_TAS1', 'ROOFTOP_VIC1']) AS DUID
)

SELECT 'storage_fuel_or_renewable_mismatch' AS rule, DUID, FuelSourceDescriptor AS detail
FROM {{ ref('dim_duid') }}
WHERE (Storage AND (COALESCE(lower(FuelSourceDescriptor), '') <> 'grid' OR Renewable))
   OR (NOT Storage AND COALESCE(lower(FuelSourceDescriptor), '') = 'grid')

UNION ALL

SELECT 'missing_rooftop_unit' AS rule, e.DUID, 'missing' AS detail
FROM expected_rooftop e
LEFT JOIN {{ ref('dim_duid') }} d ON d.DUID = e.DUID
WHERE d.DUID IS NULL

UNION ALL

SELECT 'rooftop_unit_attributes' AS rule, DUID, COALESCE(FuelSourceDescriptor, '') AS detail
FROM {{ ref('dim_duid') }}
WHERE starts_with(DUID, 'ROOFTOP_')
  AND (FuelSourceDescriptor <> 'Rooftop solar'
    OR NOT Renewable
    OR Storage
    OR RegCapMW IS NOT NULL
    OR Classification IS NOT NULL
    OR COALESCE(Owner, '') <> 'Rooftop solar (AEMO estimate)')

UNION ALL

SELECT 'battery_not_storage' AS rule, DUID, COALESCE(FuelSourceDescriptor, '') AS detail
FROM {{ ref('dim_duid') }}
WHERE lower(TechnologyType) = 'battery and inverter' AND NOT Storage

UNION ALL

SELECT 'load_with_capacity' AS rule, DUID, COALESCE(FuelSourceDescriptor, '') AS detail
FROM {{ ref('dim_duid') }}
WHERE IsLoad AND (RegCapMW IS NOT NULL OR MaxCapMW IS NOT NULL)

UNION ALL

SELECT 'negative_capacity_or_co2e' AS rule, DUID, COALESCE(FuelSourceDescriptor, '') AS detail
FROM {{ ref('dim_duid') }}
WHERE RegCapMW < 0
   OR MaxCapMW < 0
   OR StorageMWh < 0
   OR CO2eFactor < 0
