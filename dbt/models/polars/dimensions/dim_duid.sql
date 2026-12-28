-- DUID dimension (Polars): exact same 19 columns, types, casing, normalization and merge
-- semantics (insert new, update changed, delete nothing) as dbt/models/duckdb/dimensions/dim_duid.sql.
{%- set columns = ['DUID', 'Region', 'FuelSourceDescriptor', 'Participant', 'State', 'latitude',
                   'longitude', 'StationName', 'TechnologyType', 'RegCapMW', 'MaxCapMW',
                   'StorageMWh', 'Renewable', 'Classification', 'CO2eFactor', 'Storage', 'IsLoad',
                   'Plant', 'Owner'] -%}

{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['DUID'],
    on_schema_change='append_new_columns'
) }}

{% set units_sql %}
WITH
  states AS (
    SELECT 'WA1' AS RegionID, 'Western Australia' AS State
    UNION ALL SELECT 'QLD1', 'Queensland'
    UNION ALL SELECT 'NSW1', 'New South Wales'
    UNION ALL SELECT 'TAS1', 'Tasmania'
    UNION ALL SELECT 'SA1', 'South Australia'
    UNION ALL SELECT 'VIC1', 'Victoria'
  ),

  renewable_fuels AS (
    SELECT unnest(ARRAY[
      'Solar', 'Wind', 'Water', 'Bagasse', 'Biogas - sludge',
      'Landfill methane / landfill gas', 'Sewerage / waste water',
      'Rooftop solar'
    ]) AS fuel
  ),

  duid_aemo_ranked AS (
    SELECT
      regexp_replace(DUID, '\s', '', 'g') AS DUID,
      Region,
      "Fuel Source - Descriptor" AS fuel,
      Participant,
      "Station Name" AS StationName,
      "Technology Type - Descriptor" AS TechnologyType,
      TRY_CAST("Reg Cap generation (MW)" AS DOUBLE) AS RegCapMW,
      TRY_CAST("Max Cap generation (MW)" AS DOUBLE) AS MaxCapMW,
      TRY_CAST("Maximum storage capacity" AS DOUBLE) AS StorageMWh,
      TRIM(REPLACE(Classification, '*', '')) AS Classification,
      COALESCE("Dispatch Type" ILIKE '%load%', false)
        AND NOT (starts_with(DUID, 'DRX') OR starts_with(DUID, 'RT_')) AS IsLoad,
      CASE WHEN "Dispatch Type" ILIKE '%load%' THEN 1 ELSE 0 END AS priority
    FROM {{ polars_read_reference('registration') }}
    WHERE LENGTH(DUID) > 2
    UNION ALL
    SELECT
      regexp_replace(DUID, '\s', '', 'g'),
      Region,
      "Fuel Source - Descriptor",
      Participant,
      "Station Name" AS StationName,
      CAST(NULL AS VARCHAR) AS TechnologyType,
      TRY_CAST("Reg Cap generation (MW)" AS DOUBLE) AS RegCapMW,
      TRY_CAST("Max Cap generation (MW)" AS DOUBLE) AS MaxCapMW,
      TRY_CAST("Maximum storage capacity" AS DOUBLE) AS StorageMWh,
      CAST(NULL AS VARCHAR) AS Classification,
      COALESCE("Dispatch Type" ILIKE '%load%', false)
        AND NOT (starts_with(DUID, 'DRX') OR starts_with(DUID, 'RT_')) AS IsLoad,
      2 AS priority
    FROM {{ polars_read_reference('duid_unregistered') }}
    WHERE LENGTH(DUID) > 2
  ),

  duid_aemo AS (
    SELECT
      DUID,
      arg_min(Region, priority) AS Region,
      arg_min(fuel, priority) AS FuelSourceDescriptor,
      arg_min(Participant, priority) AS Participant,
      arg_min(StationName, priority) AS StationName,
      arg_min(TechnologyType, priority) AS TechnologyType,
      arg_min(RegCapMW, priority) AS RegCapMW,
      arg_min(MaxCapMW, priority) AS MaxCapMW,
      arg_min(StorageMWh, priority) AS StorageMWh,
      arg_min(Classification, priority) AS Classification,
      arg_min(IsLoad, priority) AS IsLoad
    FROM duid_aemo_ranked
    GROUP BY DUID
  ),

  duid_aemo_fixed AS (
    SELECT
      DUID,
      Region,
      CASE
        WHEN lower(trim(TechnologyType)) = 'battery and inverter' THEN 'Grid'
        WHEN IsLoad AND trim(FuelSourceDescriptor) = '-' THEN 'Water'
        WHEN lower(trim(FuelSourceDescriptor)) = 'natrual gas/ diesel' THEN 'Natural gas / diesel'
        ELSE FuelSourceDescriptor
      END AS FuelSourceDescriptor,
      Participant,
      StationName,
      TechnologyType,
      CASE WHEN NOT IsLoad THEN RegCapMW END AS RegCapMW,
      CASE WHEN NOT IsLoad THEN MaxCapMW END AS MaxCapMW,
      StorageMWh,
      Classification,
      IsLoad
    FROM duid_aemo
  ),

  wa_facilities AS (
    SELECT
      'WA1' AS Region,
      "Facility Code" AS DUID,
      "Participant Name" AS Participant
    FROM {{ polars_read_reference('facilities', infer_schema=true) }}
  ),

  wa_energy AS (
    SELECT *
    FROM {{ polars_read_reference('WA_ENERGY', infer_schema=true) }}
  ),

  duid_wa AS (
    SELECT
      wa_facilities.DUID,
      wa_facilities.Region,
      wa_energy.Technology AS FuelSourceDescriptor,
      wa_facilities.Participant,
      CAST(NULL AS VARCHAR) AS StationName,
      CAST(NULL AS VARCHAR) AS TechnologyType,
      CAST(NULL AS DOUBLE) AS RegCapMW,
      CAST(NULL AS DOUBLE) AS MaxCapMW,
      CAST(NULL AS DOUBLE) AS StorageMWh,
      CAST(NULL AS VARCHAR) AS Classification,
      false AS IsLoad
    FROM wa_facilities
    LEFT JOIN wa_energy ON wa_facilities.DUID = wa_energy.DUID
  ),

  duid_rooftop AS (
    SELECT
      'ROOFTOP_' || RegionID AS DUID,
      RegionID AS Region,
      'Rooftop solar' AS FuelSourceDescriptor,
      CAST(NULL AS VARCHAR) AS Participant,
      'Rooftop solar ' || State AS StationName,
      CAST(NULL AS VARCHAR) AS TechnologyType,
      CAST(NULL AS DOUBLE) AS RegCapMW,
      CAST(NULL AS DOUBLE) AS MaxCapMW,
      CAST(NULL AS DOUBLE) AS StorageMWh,
      CAST(NULL AS VARCHAR) AS Classification,
      false AS IsLoad
    FROM states
    WHERE RegionID <> 'WA1'
  ),

  duid_all AS (
    SELECT * FROM duid_aemo_fixed
    UNION ALL
    SELECT * FROM duid_wa
    UNION ALL
    SELECT * FROM duid_rooftop
  ),

  dualloc AS (
    SELECT DUID, GENSETID
    FROM {{ polars_read_reference('dualloc', ['DUID', 'GENSETID', 'EFFECTIVEDATE', 'VERSIONNO'], optional=true) }}
    QUALIFY rank() OVER (PARTITION BY DUID ORDER BY EFFECTIVEDATE DESC, TRY_CAST(VERSIONNO AS INT) DESC) = 1
  ),

  genunits AS (
    SELECT
      GENSETID,
      TRY_CAST(CO2E_EMISSIONS_FACTOR AS DOUBLE) AS factor,
      TRY_CAST(REGISTEREDCAPACITY AS DOUBLE) AS capacity
    FROM {{ polars_read_reference('genunits', ['GENSETID', 'CO2E_EMISSIONS_FACTOR', 'REGISTEREDCAPACITY'], optional=true) }}
  ),

  co2e AS (
    SELECT
      dualloc.DUID,
      CAST(ROUND(COALESCE(SUM(factor * capacity) / NULLIF(SUM(capacity), 0), AVG(factor)), 8) AS DOUBLE) AS factor
    FROM dualloc
    JOIN genunits ON genunits.GENSETID = dualloc.GENSETID
    WHERE factor IS NOT NULL
    GROUP BY dualloc.DUID
  ),

  -- Polars SQL matches column names case-sensitively: geo_data.csv header is `DUID`.
  geo AS (
    SELECT
      DUID AS duid,
      CAST(MAX(latitude) AS DOUBLE) AS latitude,
      CAST(MAX(longitude) AS DOUBLE) AS longitude
    FROM {{ polars_read_reference('geo_data', infer_schema=true) }}
    WHERE latitude IS NOT NULL
    GROUP BY DUID
  ),

  units AS (
    SELECT
      a.DUID,
      first(a.Region) AS Region,
      first(UPPER(LEFT(TRIM(a.FuelSourceDescriptor), 1)) || LOWER(SUBSTR(TRIM(a.FuelSourceDescriptor), 2))) AS FuelSourceDescriptor,
      first(a.Participant) AS Participant,
      first(states.State) AS State,
      first(geo.latitude) AS latitude,
      first(geo.longitude) AS longitude,
      first(a.StationName) AS StationName,
      first(a.TechnologyType) AS TechnologyType,
      first(a.RegCapMW) AS RegCapMW,
      first(a.MaxCapMW) AS MaxCapMW,
      first(a.StorageMWh) AS StorageMWh,
      first(renewable_fuels.fuel IS NOT NULL) AS Renewable,
      first(a.Classification) AS Classification,
      first(co2e.factor) AS CO2eFactor,
      first(COALESCE(LOWER(TRIM(a.FuelSourceDescriptor)) = 'grid', false)) AS Storage,
      first(a.IsLoad) AS IsLoad
    FROM duid_all a
    JOIN states ON a.Region = states.RegionID
    LEFT JOIN geo ON a.DUID = geo.duid
    LEFT JOIN co2e ON co2e.DUID = a.DUID
    LEFT JOIN renewable_fuels ON LOWER(renewable_fuels.fuel) = LOWER(TRIM(a.FuelSourceDescriptor))
    GROUP BY a.DUID
  ),

  trimmed AS (
    SELECT * REPLACE (
      NULLIF(TRIM(REPLACE(StationName, ' ', ' ')), '') AS StationName,
      NULLIF(TRIM(REPLACE(Participant, ' ', ' ')), '') AS Participant,
      NULLIF(TRIM(REPLACE(TechnologyType, ' ', ' ')), '') AS TechnologyType
    )
    FROM units
  )

SELECT
  DUID,
  Region,
  FuelSourceDescriptor,
  MAX(Participant) OVER (PARTITION BY LOWER(Participant)) AS Participant,
  State,
  latitude,
  longitude,
  MAX(StationName) OVER (PARTITION BY LOWER(StationName)) AS StationName,
  MAX(TechnologyType) OVER (PARTITION BY LOWER(TechnologyType)) AS TechnologyType,
  RegCapMW,
  MaxCapMW,
  StorageMWh,
  Renewable,
  Classification,
  CO2eFactor,
  Storage,
  IsLoad,
  COALESCE(MAX(StationName) OVER (PARTITION BY LOWER(StationName)), DUID) AS Plant,
  COALESCE(
    MAX(Participant) OVER (PARTITION BY LOWER(Participant)),
    CASE WHEN starts_with(DUID, 'ROOFTOP_') THEN 'Rooftop solar (AEMO estimate)' END
  ) AS Owner
FROM trimmed
{%- endset %}

{%- if execute and is_incremental() and flags.WHICH in ('run', 'build', 'retry') -%}
  {%- set result = run_query(
        'SELECT COUNT(*) FROM (SELECT ' ~ columns | join(', ') ~ ' FROM (' ~ units_sql ~ ') u'
        ~ ' EXCEPT SELECT ' ~ columns | join(', ') ~ ' FROM ' ~ this ~ ') diff') -%}
  {%- set has_changes = result and result.rows[0][0] > 0 -%}
{%- else -%}
  {%- set has_changes = true -%}
{%- endif -%}

{% if has_changes %}
SELECT {{ columns | join(', ') }} FROM ({{ units_sql }}) u
{% if is_incremental() %}
EXCEPT
SELECT {{ columns | join(', ') }} FROM {{ this }}
{% endif %}
{% else %}
{{ nothing_to_do() }}
{% endif %}
