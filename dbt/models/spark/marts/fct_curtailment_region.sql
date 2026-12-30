-- Curtailed and available energy per region, day and fuel (Sail): exact same Iceberg schema,
-- types and full row-replacing merge (update changed, insert new, delete stale 'aemo' rows)
-- as dbt/models/duckdb/marts/fct_curtailment_region.sql.
{{ config(merge_config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['REGIONID', 'date', 'fuel'],
    merge_clauses={
      'when_matched': [{
        'condition': ['DBT_INTERNAL_DEST.`curtailed_mwh` IS DISTINCT FROM DBT_INTERNAL_SOURCE.`curtailed_mwh`'
                      ~ ' OR DBT_INTERNAL_DEST.`available_mwh` IS DISTINCT FROM DBT_INTERNAL_SOURCE.`available_mwh`'
                      ~ ' OR DBT_INTERNAL_DEST.`source` IS DISTINCT FROM DBT_INTERNAL_SOURCE.`source`'],
        'action': 'update', 'mode': 'by_name'}],
      'when_not_matched': [
        {'action': 'insert', 'mode': 'by_name'},
        {'by': 'source', 'condition': "DBT_INTERNAL_DEST.`source` = 'aemo'", 'action': 'delete'}]
    },
    schema='mart',
    tags=['powerbi']
)) }}

{%- set farms_min, farms_max = date_bounds(ref('fct_curtailment'), 'date') %}

WITH
farms AS (
  SELECT d.Region AS REGIONID, c.date, d.FuelSourceDescriptor AS fuel,
    SUM(c.curtailed_mwh) AS curtailed_mwh, SUM(c.available_mwh) AS available_mwh
  FROM {{ ref('fct_curtailment') }} c
  JOIN {{ ref('dim_duid') }} d ON d.DUID = c.DUID
  WHERE d.FuelSourceDescriptor IN ('Wind', 'Solar')
  GROUP BY d.Region, c.date, d.FuelSourceDescriptor
),

aemo AS (
  SELECT REGIONID, date, fuel,
    SUM(curtailed) / 12.0 AS curtailed_mwh, SUM(available) / 12.0 AS available_mwh
  FROM (
    SELECT REGIONID, date, 'Wind' AS fuel, wind_curtailed AS curtailed, wind_available AS available
    FROM {{ ref('fct_region') }}
    {%- if farms_max %} WHERE date > DATE '{{ farms_max }}'{% endif %}
    UNION ALL
    SELECT REGIONID, date, 'Solar' AS fuel, solar_curtailed AS curtailed, solar_available AS available
    FROM {{ ref('fct_region') }}
    {%- if farms_max %} WHERE date > DATE '{{ farms_max }}'{% endif %}
  ) t
  WHERE available IS NOT NULL
  GROUP BY REGIONID, date, fuel
)

SELECT REGIONID, date, fuel, CAST(curtailed_mwh AS DECIMAL(18, 4)) AS curtailed_mwh,
  CAST(available_mwh AS DECIMAL(18, 4)) AS available_mwh, 'farms' AS source
FROM farms
UNION ALL
SELECT REGIONID, date, fuel, CAST(curtailed_mwh AS DECIMAL(18, 4)) AS curtailed_mwh,
  CAST(available_mwh AS DECIMAL(18, 4)) AS available_mwh, 'aemo' AS source
FROM aemo
