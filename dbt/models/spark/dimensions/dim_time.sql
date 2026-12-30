-- The 288 five-minute times of a day (Sail): exact same schema as
-- dbt/models/duckdb/dimensions/dim_time.sql.
{{ config(merge_config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['time'],
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    tags=['powerbi']
)) }}

{% if is_incremental() %}
{{ nothing_to_do() }}
{% else %}
SELECT
  CAST(CAST(minute DIV 60 AS INT) * 100 + CAST(minute % 60 AS INT) AS INT) AS time,
  CAST(minute AS INT) AS minute,
  CAST(minute DIV 60 AS INT) AS hour
FROM (SELECT explode(sequence(0, 1435, 5)) AS minute) t
{% endif %}
