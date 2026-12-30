-- Curtailed energy per semi-scheduled unit and whole day (Sail): exact same Iceberg schema,
-- types and logic as dbt/models/duckdb/marts/fct_curtailment.sql.
{{ config(merge_config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['DUID', 'date'],
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    schema='mart',
    tags=['powerbi']
)) }}

{%- set ranges = pending_day_ranges() %}

{% if is_incremental() and not has_whole_days(ranges) %}
{{ nothing_to_do() }}
{% else %}
WITH
days AS (
  {{ whole_days(ranges) }}
),
intervals AS (
  SELECT DUID, DATE AS date, MAX(AVAILABILITY) AS available, MAX(TOTALCLEARED) AS target
  FROM {{ ref('fct_scada') }}
  WHERE INTERVENTION = 0
    AND {{ date_ranges_sql(ranges, 'DATE') }}
    AND DATE IN (SELECT date FROM days)
    AND DUID IN (SELECT DUID FROM {{ ref('dim_duid') }} WHERE Classification = 'Semi-Scheduled')
  GROUP BY DUID, DATE, SETTLEMENTDATE
)

SELECT
  DUID,
  date,
  CAST(SUM(GREATEST(available - target, 0)) / 12.0 AS DECIMAL(18, 4)) AS curtailed_mwh,
  CAST(SUM(available) / 12.0 AS DECIMAL(18, 4)) AS available_mwh
FROM intervals
GROUP BY DUID, date
HAVING SUM(available) > 0
{% endif %}
