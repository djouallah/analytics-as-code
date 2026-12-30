-- depends_on: {{ ref('fct_scada_today') }}
-- depends_on: {{ ref('fct_price_today') }}
-- depends_on: {{ ref('fct_price') }}
-- depends_on: {{ ref('fct_rooftop') }}
-- depends_on: {{ ref('fct_region') }}

-- Power BI-facing summary at (date, time, DUID) (Sail): exact same Iceberg schema,
-- DECIMAL(18, 4) types, UTC cutoff timestamp, rooftop interpolation and date-range scoping
-- as dbt/models/duckdb/marts/fct_summary.sql.
{{ config(merge_config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['date', 'time', 'DUID'],
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    schema='mart',
    tags=['powerbi']
)) }}

{%- set scoped = is_incremental() %}
{%- set process_limit = env_var('process_limit', '1000') | int %}
{%- set day = modules.datetime.timedelta(days=1) %}
{%- set scada_min, scada_max = date_bounds(ref('fct_scada'), 'DATE') %}
{%- set summary_min, summary_max = date_bounds(this, 'date') if scoped else (none, none) %}

{%- set ranges = [] %}
{%- set scada_max_ts = none %}
{%- set scada_max_epoch = none %}
{%- if scada_max %}
  {%- set window_from = scada_max - 6 * day %}
  {%- if scoped %}
    {%- do ranges.append((window_from, none)) %}
    {%- set frontier = window_from if summary_min is none or summary_min > window_from else summary_min %}
    {%- if scada_min and frontier > scada_min %}
      {%- do ranges.append((frontier - process_limit * day, frontier)) %}
    {%- endif %}
  {%- else %}
    {%- do ranges.append((scada_max - (process_limit - 1) * day, none)) %}
  {%- endif %}
  {%- if execute %}
    {%- set ts_row = run_query("SELECT CAST(MAX(SETTLEMENTDATE) AS STRING), MAX(CAST(SETTLEMENTDATE AS BIGINT)) FROM "
                                ~ ref('fct_scada') ~ " WHERE DATE >= DATE '" ~ scada_max ~ "'").rows[0] %}
    {%- set scada_max_ts = ts_row[0] %}
    {%- set scada_max_epoch = ts_row[1] %}
  {%- endif %}
{%- endif %}
{%- set backfill_rooftop = var('backfill_rooftop', false) %}
{%- set both_until_epoch = none %}
{%- if execute and flags.WHICH in ('run', 'build', 'retry') %}
  {%- set both_until_epoch = run_query(
        "SELECT MIN(newest) FROM (SELECT REGIONID, MAX(unix_timestamp(CAST(date AS TIMESTAMP)) "
        ~ "+ (CAST(time DIV 100 AS INT) * 60 + CAST(time % 100 AS INT)) * 60) AS newest "
        ~ "FROM " ~ ref('fct_rooftop') ~ " GROUP BY REGIONID) t"
      ).rows[0][0] %}
{%- endif %}
{%- if execute %}
  {%- do log("fct_summary: both sources until epoch " ~ both_until_epoch ~ (", rooftop backfill: all of its history" if backfill_rooftop else ""), info=True) %}
  {%- do log("fct_summary: fct_scada " ~ scada_min ~ " .. " ~ scada_max ~ " (newest interval " ~ scada_max_ts
             ~ "), this " ~ summary_min ~ " .. " ~ summary_max ~ "; recomputing " ~ ranges_text(ranges), info=True) %}
{%- endif %}

WITH
dispatch_duids AS (
  SELECT DISTINCT DUID FROM {{ ref('fct_scada') }}
  WHERE {{ date_ranges_sql(ranges, 'DATE') }}
),

daily_summary AS (
  {%- for lo, hi in ranges %}
  SELECT
    s.DATE AS date,
    CAST(date_format(s.SETTLEMENTDATE, 'HHmm') AS INT) AS time,
    s.DUID,
    MAX(CASE WHEN d.IsLoad THEN -ABS(s.INITIALMW) ELSE s.INITIALMW END) AS mw,
    MAX(p.RRP) AS price
  FROM {{ ref('fct_scada') }} s
  JOIN {{ ref('dim_duid') }} d ON s.DUID = d.DUID
  JOIN {{ ref('fct_price') }} p
    ON CAST(s.SETTLEMENTDATE AS BIGINT) = CAST(p.SETTLEMENTDATE AS BIGINT)
   AND d.Region = p.REGIONID
  WHERE
    s.INTERVENTION = 0
    AND s.INITIALMW <> 0
    AND p.INTERVENTION = 0
    AND {{ date_ranges_sql([(lo, hi)], 's.DATE') }}
    AND {{ date_ranges_sql([(lo, hi)], 'p.DATE') }}
  GROUP BY s.DATE, CAST(date_format(s.SETTLEMENTDATE, 'HHmm') AS INT), s.DUID

  UNION ALL
  {%- endfor %}

  SELECT
    s.DATE AS date,
    CAST(date_format(s.SETTLEMENTDATE, 'HHmm') AS INT) AS time,
    s.DUID,
    MAX(CASE WHEN d.IsLoad THEN -ABS(s.INITIALMW) ELSE s.INITIALMW END) AS mw,
    MAX(p.RRP) AS price
  FROM {{ ref('fct_scada_today') }} s
  JOIN {{ ref('dim_duid') }} d ON s.DUID = d.DUID
  JOIN {{ ref('fct_price_today') }} p
    ON CAST(s.SETTLEMENTDATE AS BIGINT) = CAST(p.SETTLEMENTDATE AS BIGINT)
   AND d.Region = p.REGIONID
  WHERE
    s.INITIALMW <> 0
    AND p.INTERVENTION = 0
    AND s.DUID IN (SELECT DUID FROM dispatch_duids)
    {%- if scada_max_epoch %}
    AND s.DATE >= DATE '{{ scada_max }}'
    AND p.DATE >= DATE '{{ scada_max }}'
    AND CAST(s.SETTLEMENTDATE AS BIGINT) > {{ scada_max_epoch }}
    {%- else %}
    AND FALSE
    {%- endif %}
  GROUP BY s.DATE, CAST(date_format(s.SETTLEMENTDATE, 'HHmm') AS INT), s.DUID
),

rooftop_half_hours AS (
  SELECT REGIONID, date, time, mw, CAST(time DIV 100 AS INT) * 60 + CAST(time % 100 AS INT) AS minute
  FROM {{ ref('fct_rooftop') }}
),

steps AS (
  SELECT explode(sequence(0, 5)) AS step
),

rooftop AS (
  SELECT
    a.date,
    CAST(CAST((a.minute + 5 * s.step) DIV 60 AS INT) * 100 + CAST((a.minute + 5 * s.step) % 60 AS INT) AS INT) AS time,
    concat('ROOFTOP_', a.REGIONID) AS DUID,
    a.REGIONID,
    CASE WHEN s.step = 0 THEN CAST(a.mw AS DOUBLE) ELSE CAST(a.mw AS DOUBLE) + (CAST(b.mw AS DOUBLE) - CAST(a.mw AS DOUBLE)) * s.step / 6.0 END AS mw
  FROM rooftop_half_hours a
  CROSS JOIN steps s
  LEFT JOIN rooftop_half_hours b
    ON b.REGIONID = a.REGIONID
   AND b.date = CASE WHEN a.minute = 1410 THEN date_add(a.date, 1) ELSE a.date END
   AND b.minute = CASE WHEN a.minute = 1410 THEN 0 ELSE a.minute + 30 END
  WHERE (s.step = 0 OR b.mw IS NOT NULL)
    {%- if not backfill_rooftop %}
    AND {{ date_ranges_sql(ranges, 'a.date') }}
    {%- endif %}
),

summary AS (
  SELECT date, time, DUID, CAST(mw AS DOUBLE) AS mw, CAST(price AS DOUBLE) AS price FROM daily_summary
  UNION ALL
  SELECT r.date, r.time, r.DUID, r.mw, CAST(p.price AS DOUBLE) AS price
  FROM rooftop r
  JOIN {{ ref('fct_region') }} p ON p.REGIONID = r.REGIONID AND p.date = r.date AND p.time = r.time
  WHERE r.mw <> 0
    {%- if not backfill_rooftop %}
    AND {{ date_ranges_sql(ranges, 'p.date') }}
    {%- endif %}
)

SELECT
  date,
  time,
  DUID,
  CAST(mw AS DECIMAL(18, 4)) AS mw,
  CAST(price AS DECIMAL(18, 4)) AS price,
  GREATEST(
    {%- if scada_max_epoch %}
    timestamp_seconds({{ scada_max_epoch }}),
    {%- else %}
    TIMESTAMP '1900-01-01 00:00:00',
    {%- endif %}
    COALESCE((SELECT MAX(SETTLEMENTDATE) FROM {{ ref('fct_scada_today') }}
              {%- if scada_max %} WHERE DATE >= DATE '{{ scada_max }}'{% else %} WHERE FALSE{% endif %}),
             TIMESTAMP '1900-01-01 00:00:00')
  ) AS cutoff
FROM summary
{%- if both_until_epoch %}
WHERE unix_timestamp(CAST(date AS TIMESTAMP)) + (CAST(time DIV 100 AS INT) * 60 + CAST(time % 100 AS INT)) * 60 <= {{ both_until_epoch }}
{%- endif %}
