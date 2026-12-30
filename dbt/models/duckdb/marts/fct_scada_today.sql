-- Insert-only merge (WHEN MATCHED THEN DO NOTHING): every commit stays a single
-- append snapshot -- the OneLake catalog rejects commits that mix delete files and
-- data files (BadRequest 400) -- while re-processed files dedupe on the unique_key
-- instead of double-inserting. That only holds ACROSS batches: MERGE inserts every
-- not-matched source row, so the pre-hook's DISTINCT (macros/pending_archive_files.sql)
-- is what stops one file being read twice within a batch (the log is append-only and
-- lists a file once per run it waited).
{{ config(merge_config(
    materialized='incremental',
    incremental_strategy='merge',
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    unique_key=['file', 'DUID', 'SETTLEMENTDATE'],
    pre_hook="{{ set_pending_archive_paths('scada_today_paths', 'scada_today') }}",
    post_hook={"sql": "{{ record_processed_files('scada_today_paths') }}", "transaction": false}
)) }}

{% set csv_archive_path = get_csv_archive_path() %}

{%- set check_files_query -%}
{{ pending_archive_count('scada_today') }}
{%- endset -%}

{%- if execute and flags.WHICH in ('run', 'build', 'retry') -%}
  {%- set files_result = run_query(check_files_query) -%}
  {#- A first build reads what there is, nothing included: the table has to exist. -#}
  {%- set has_files = (files_result and files_result.rows[0][0] > 0) or load_relation(this) is none -%}
{%- else -%}
  {%- set has_files = true -%}
{%- endif -%}

{% if has_files %}
WITH scada_staging AS (
  SELECT *
  FROM read_csv(
    {{ archive_source('aemo', 'dispatch_scada') }},
    {% if target.type == 'iceblood' %}parallel = false, delim = ',',{% endif %}
    skip = 1,
    header = 0,
    all_varchar = 1,
    columns = {
      'I': 'VARCHAR',
      'DISPATCH': 'VARCHAR',
      'UNIT_SCADA': 'VARCHAR',
      'xx': 'VARCHAR',
      'SETTLEMENTDATE': 'timestamp',
      'DUID': 'VARCHAR',
      'SCADAVALUE': 'double',
      'LASTCHANGED': 'timestamp'
      {{ iceblood_padding(8) }}
    },
    filename = 1,
    null_padding = true,
    ignore_errors = 1,
    auto_detect = false,
    hive_partitioning = false
  )
  WHERE I = 'D' AND SCADAVALUE != 0
)

SELECT
  DUID,
  SCADAVALUE AS INITIALMW,
  {{ parse_filename('filename') }} AS file,
  CAST(SETTLEMENTDATE AS TIMESTAMPTZ) AS SETTLEMENTDATE,
  CAST(LASTCHANGED AS TIMESTAMPTZ) AS LASTCHANGED,
  CAST(SETTLEMENTDATE AS DATE) AS DATE,
  CAST(YEAR(SETTLEMENTDATE) AS INT) AS YEAR
FROM scada_staging
{% else %}
-- No unprocessed files: empty result keeps existing data untouched
{{ nothing_to_do() }}
{% endif %}
