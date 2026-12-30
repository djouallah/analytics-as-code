-- DUID dimension (Sail): exact same 19 columns, types, casing, normalization and merge
-- semantics (insert new, update changed, delete nothing) as dbt/models/duckdb/dimensions/dim_duid.sql.
{%- set columns = ['DUID', 'Region', 'FuelSourceDescriptor', 'Participant', 'State', 'latitude',
                   'longitude', 'StationName', 'TechnologyType', 'RegCapMW', 'MaxCapMW',
                   'StorageMWh', 'Renewable', 'Classification', 'CO2eFactor', 'Storage', 'IsLoad',
                   'Plant', 'Owner'] -%}
{%- set changed = [] -%}
{%- for c in columns if c != 'DUID' -%}
  {%- do changed.append('DBT_INTERNAL_DEST.`' ~ c ~ '` IS DISTINCT FROM DBT_INTERNAL_SOURCE.`' ~ c ~ '`') -%}
{%- endfor -%}

{{ config(merge_config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['DUID'],
    merge_clauses={
      'when_matched': [{'condition': [changed | join(' OR ')], 'action': 'update', 'mode': 'by_name'}],
      'when_not_matched': [{'action': 'insert', 'mode': 'by_name'}]
    },
    on_schema_change='sync_all_columns'
)) }}

{%- if execute and flags.WHICH in ('run', 'build', 'retry') %}
  {%- do run_query(sail_register_reference_view('sail_registration', 'registration')) %}
  {%- do run_query(sail_register_reference_view('sail_duid_unregistered', 'duid_unregistered')) %}
  {%- do run_query(sail_register_reference_view('sail_facilities', 'facilities', infer_schema=true)) %}
  {%- do run_query(sail_register_reference_view('sail_wa_energy', 'WA_ENERGY', infer_schema=true)) %}
  {%- do run_query(sail_register_reference_view('sail_geo_data', 'geo_data', infer_schema=true)) %}
  {%- do run_query(sail_register_reference_view('sail_dualloc', 'dualloc',
        columns=['DUID', 'GENSETID', 'EFFECTIVEDATE', 'VERSIONNO'], optional=true)) %}
  {%- do run_query(sail_register_reference_view('sail_genunits', 'genunits',
        columns=['GENSETID', 'CO2E_EMISSIONS_FACTOR', 'REGISTEREDCAPACITY'], optional=true)) %}
{%- endif %}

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
    SELECT explode(array(
      'Solar', 'Wind', 'Water', 'Bagasse', 'Biogas - sludge',
      'Landfill methane / landfill gas', 'Sewerage / waste water',
      'Rooftop solar'
    )) AS fuel
  ),

  duid_aemo_ranked AS (
    SELECT
      translate(DUID, concat(' ', char(9), char(10), char(13)), '') AS DUID,
      Region,
      `Fuel Source - Descriptor` AS fuel,
      Participant,
      `Station Name` AS StationName,
      `Technology Type - Descriptor` AS TechnologyType,
      TRY_CAST(`Reg Cap generation (MW)` AS DOUBLE) AS RegCapMW,
      TRY_CAST(`Max Cap generation (MW)` AS DOUBLE) AS MaxCapMW,
      TRY_CAST(`Maximum storage capacity` AS DOUBLE) AS StorageMWh,
      trim(replace(Classification, '*', '')) AS Classification,
      coalesce(lower(`Dispatch Type`) LIKE '%load%', false)
        AND NOT (startswith(DUID, 'DRX') OR startswith(DUID, 'RT_')) AS IsLoad,
      CASE WHEN lower(`Dispatch Type`) LIKE '%load%' THEN 1 ELSE 0 END AS priority
    FROM sail_registration
    WHERE length(DUID) > 2
    UNION ALL
    SELECT
      translate(DUID, concat(' ', char(9), char(10), char(13)), '') AS DUID,
      Region,
      `Fuel Source - Descriptor` AS fuel,
      Participant,
      `Station Name` AS StationName,
      CAST(NULL AS STRING) AS TechnologyType,
      TRY_CAST(`Reg Cap generation (MW)` AS DOUBLE) AS RegCapMW,
      TRY_CAST(`Max Cap generation (MW)` AS DOUBLE) AS MaxCapMW,
      TRY_CAST(`Maximum storage capacity` AS DOUBLE) AS StorageMWh,
      CAST(NULL AS STRING) AS Classification,
      coalesce(lower(`Dispatch Type`) LIKE '%load%', false)
        AND NOT (startswith(DUID, 'DRX') OR startswith(DUID, 'RT_')) AS IsLoad,
      2 AS priority
    FROM sail_duid_unregistered
    WHERE length(DUID) > 2
  ),

  duid_aemo AS (
    SELECT
      DUID,
      min_by(Region, priority) AS Region,
      min_by(fuel, priority) AS FuelSourceDescriptor,
      min_by(Participant, priority) AS Participant,
      min_by(StationName, priority) AS StationName,
      min_by(TechnologyType, priority) AS TechnologyType,
      min_by(RegCapMW, priority) AS RegCapMW,
      min_by(MaxCapMW, priority) AS MaxCapMW,
      min_by(StorageMWh, priority) AS StorageMWh,
      min_by(Classification, priority) AS Classification,
      min_by(IsLoad, priority) AS IsLoad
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
      `Facility Code` AS DUID,
      `Participant Name` AS Participant
    FROM sail_facilities
  ),

  duid_wa AS (
    SELECT
      wa_facilities.DUID,
      wa_facilities.Region,
      sail_wa_energy.Technology AS FuelSourceDescriptor,
      wa_facilities.Participant,
      CAST(NULL AS STRING) AS StationName,
      CAST(NULL AS STRING) AS TechnologyType,
      CAST(NULL AS DOUBLE) AS RegCapMW,
      CAST(NULL AS DOUBLE) AS MaxCapMW,
      CAST(NULL AS DOUBLE) AS StorageMWh,
      CAST(NULL AS STRING) AS Classification,
      false AS IsLoad
    FROM wa_facilities
    LEFT JOIN sail_wa_energy ON wa_facilities.DUID = sail_wa_energy.DUID
  ),

  duid_rooftop AS (
    SELECT
      concat('ROOFTOP_', RegionID) AS DUID,
      RegionID AS Region,
      'Rooftop solar' AS FuelSourceDescriptor,
      CAST(NULL AS STRING) AS Participant,
      concat('Rooftop solar ', State) AS StationName,
      CAST(NULL AS STRING) AS TechnologyType,
      CAST(NULL AS DOUBLE) AS RegCapMW,
      CAST(NULL AS DOUBLE) AS MaxCapMW,
      CAST(NULL AS DOUBLE) AS StorageMWh,
      CAST(NULL AS STRING) AS Classification,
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

  dualloc_ranked AS (
    SELECT
      DUID,
      GENSETID,
      rank() OVER (PARTITION BY DUID ORDER BY EFFECTIVEDATE DESC, TRY_CAST(VERSIONNO AS INT) DESC) AS rn
    FROM sail_dualloc
  ),

  dualloc AS (
    SELECT DUID, GENSETID
    FROM dualloc_ranked
    WHERE rn = 1
  ),

  genunits AS (
    SELECT
      GENSETID,
      TRY_CAST(CO2E_EMISSIONS_FACTOR AS DOUBLE) AS factor,
      TRY_CAST(REGISTEREDCAPACITY AS DOUBLE) AS capacity
    FROM sail_genunits
  ),

  co2e AS (
    SELECT
      dualloc.DUID,
      round(coalesce(sum(factor * capacity) / nullif(sum(capacity), 0), avg(factor)), 8) AS factor
    FROM dualloc
    JOIN genunits ON genunits.GENSETID = dualloc.GENSETID
    WHERE factor IS NOT NULL
    GROUP BY dualloc.DUID
  ),

  geo AS (
    SELECT
      duid,
      CAST(max(latitude) AS DOUBLE) AS latitude,
      CAST(max(longitude) AS DOUBLE) AS longitude
    FROM sail_geo_data
    WHERE latitude IS NOT NULL
    GROUP BY duid
  ),

  units AS (
    SELECT
      a.DUID,
      first(a.Region) AS Region,
      first(concat(
        upper(substring(trim(a.FuelSourceDescriptor), 1, 1)),
        lower(substring(trim(a.FuelSourceDescriptor), 2))
      )) AS FuelSourceDescriptor,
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
      first(coalesce(lower(trim(a.FuelSourceDescriptor)) = 'grid', false)) AS Storage,
      first(a.IsLoad) AS IsLoad
    FROM duid_all a
    JOIN states ON a.Region = states.RegionID
    LEFT JOIN geo ON a.DUID = geo.duid
    LEFT JOIN co2e ON co2e.DUID = a.DUID
    LEFT JOIN renewable_fuels ON lower(renewable_fuels.fuel) = lower(trim(a.FuelSourceDescriptor))
    GROUP BY a.DUID
  ),

  trimmed AS (
    SELECT
      DUID,
      Region,
      FuelSourceDescriptor,
      nullif(trim(replace(Participant, char(160), ' ')), '') AS Participant,
      State,
      latitude,
      longitude,
      nullif(trim(replace(StationName, char(160), ' ')), '') AS StationName,
      nullif(trim(replace(TechnologyType, char(160), ' ')), '') AS TechnologyType,
      RegCapMW,
      MaxCapMW,
      StorageMWh,
      Renewable,
      Classification,
      CO2eFactor,
      Storage,
      IsLoad
    FROM units
  )

SELECT
  DUID,
  Region,
  FuelSourceDescriptor,
  max(Participant) OVER (PARTITION BY lower(Participant)) AS Participant,
  State,
  latitude,
  longitude,
  max(StationName) OVER (PARTITION BY lower(StationName)) AS StationName,
  max(TechnologyType) OVER (PARTITION BY lower(TechnologyType)) AS TechnologyType,
  RegCapMW,
  MaxCapMW,
  StorageMWh,
  Renewable,
  Classification,
  CO2eFactor,
  Storage,
  IsLoad,
  coalesce(max(StationName) OVER (PARTITION BY lower(StationName)), DUID) AS Plant,
  coalesce(
    max(Participant) OVER (PARTITION BY lower(Participant)),
    CASE WHEN startswith(DUID, 'ROOFTOP_') THEN 'Rooftop solar (AEMO estimate)' END
  ) AS Owner
FROM trimmed
{%- endset %}

{%- if execute and is_incremental() and flags.WHICH in ('run', 'build', 'retry') -%}
  {%- set result = run_query(
        'SELECT count(*) FROM (SELECT ' ~ columns | join(', ') ~ ' FROM (' ~ units_sql ~ ') u'
        ~ ' EXCEPT SELECT ' ~ columns | join(', ') ~ ' FROM ' ~ this ~ ') diff') -%}
  {%- set has_changes = result and result.rows[0][0] > 0 -%}
{%- else -%}
  {%- set has_changes = true -%}
{%- endif -%}

{% if has_changes %}
{{ units_sql }}
{% else %}
{{ nothing_to_do() }}
{% endif %}
