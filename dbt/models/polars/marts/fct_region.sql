-- Regional 5-minute price, demand, net interchange & semi-scheduled wind/solar (Polars):
-- exact same Iceberg schema, types and insert-only semantics as dbt/models/duckdb/marts/fct_region.sql.
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['REGIONID', 'date', 'time'],
    schema='mart',
    tags=['powerbi']
) }}

{%- set price_min, price_max = date_bounds(ref('fct_price'), 'DATE') %}
{%- set window_from = price_max - modules.datetime.timedelta(days=6) if is_incremental() and price_max else none %}
{%- if execute %}
  {%- do log("fct_region: fct_price " ~ price_min ~ " .. " ~ price_max ~ "; recomputing "
             ~ (window_from | string ~ " .. open" if window_from else "everything"), info=True) %}
{%- endif %}
{%- set in_window = "AND DATE >= DATE '" ~ window_from ~ "'" if window_from else "" %}

WITH
price_today AS (
  SELECT REGIONID, SETTLEMENTDATE, MAX(DATE) AS date, MAX(RRP) AS price
  FROM {{ ref('fct_price_today') }}
  WHERE INTERVENTION = 0 {{ in_window }}
  GROUP BY REGIONID, SETTLEMENTDATE
),
regionsum AS (
  SELECT
    REGIONID,
    SETTLEMENTDATE,
    MAX(TOTALDEMAND) AS demand,
    MAX(NETINTERCHANGE) AS net_interchange,
    MAX(SS_WIND_AVAILABILITY) AS wind_available,
    GREATEST(MAX(SS_WIND_AVAILABILITY) - MAX(SS_WIND_CLEAREDMW), 0) AS wind_curtailed,
    MAX(SS_SOLAR_AVAILABILITY) AS solar_available,
    GREATEST(MAX(SS_SOLAR_AVAILABILITY) - MAX(SS_SOLAR_CLEAREDMW), 0) AS solar_curtailed
  FROM {{ ref('fct_regionsum_today') }}
  WHERE INTERVENTION = 0 {{ in_window }}
  GROUP BY REGIONID, SETTLEMENTDATE
),
intraday AS (
  SELECT p.REGIONID, p.SETTLEMENTDATE, p.date, p.price, r.demand, r.net_interchange,
    r.wind_available, r.wind_curtailed, r.solar_available, r.solar_curtailed
  FROM price_today p
  JOIN regionsum r ON r.REGIONID = p.REGIONID AND r.SETTLEMENTDATE = p.SETTLEMENTDATE
),
daily AS (
  SELECT REGIONID, SETTLEMENTDATE, MAX(DATE) AS date, MAX(RRP) AS price,
    MAX(TOTALDEMAND) AS demand, MAX(NETINTERCHANGE) AS net_interchange
  FROM {{ ref('fct_price') }}
  WHERE INTERVENTION = 0 {{ in_window }}
  GROUP BY REGIONID, SETTLEMENTDATE
),
intervals AS (
  SELECT * FROM intraday
  UNION ALL
  SELECT d.REGIONID, d.SETTLEMENTDATE, d.date, d.price, d.demand, d.net_interchange,
    CAST(NULL AS DOUBLE), CAST(NULL AS DOUBLE), CAST(NULL AS DOUBLE), CAST(NULL AS DOUBLE)
  FROM daily d
  WHERE NOT EXISTS (
    SELECT 1 FROM intraday i
    WHERE i.REGIONID = d.REGIONID AND i.SETTLEMENTDATE = d.SETTLEMENTDATE
  )
),
batch AS (
  SELECT
    REGIONID,
    date,
    CAST(strftime(SETTLEMENTDATE, '%H%M') AS INT) AS time,
    CAST(price AS DECIMAL(18, 4)) AS price,
    CAST(demand AS DECIMAL(18, 4)) AS demand,
    CAST(net_interchange AS DECIMAL(18, 4)) AS net_interchange,
    CAST(wind_available AS DECIMAL(18, 4)) AS wind_available,
    CAST(wind_curtailed AS DECIMAL(18, 4)) AS wind_curtailed,
    CAST(solar_available AS DECIMAL(18, 4)) AS solar_available,
    CAST(solar_curtailed AS DECIMAL(18, 4)) AS solar_curtailed
  FROM intervals
)

SELECT b.*
FROM batch b
{% if is_incremental() %}
LEFT JOIN (
  SELECT REGIONID, date, time FROM {{ this }}
  {% if window_from %}WHERE date >= DATE '{{ window_from }}'{% endif %}
) t ON t.REGIONID = b.REGIONID AND t.date = b.date AND t.time = b.time
WHERE t.REGIONID IS NULL
{% endif %}
