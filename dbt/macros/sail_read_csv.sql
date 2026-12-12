{#-- How the Sail tree's landing fact and dimension models read archived CSVs from OneLake Files/.
     Ported from djouallah/lakehouse_benchmark (workload/macros/spark_read_csv.sql) and adapted to
     this repo's `landing.processed_files` watermark, multi-folder feeds (fct_interconnector_today,
     fct_rooftop_pv), and gzipped `.CSV.gz` archive.

     Lifecycle of a Sail landing fact model:
       1. Compile-time check: `sail_has_pending_files(source_type)` counts pending files in
          `csv_archive_log.parquet` (`archive_log()`) minus `processed_files`. If 0 and target exists, model renders
          `nothing_to_do()` and the materialization skips everything.
       2. pre_hook `sail_stage_table(record, source_type, cols, filter_sql)`:
            - resolves up to `process_limit` pending (archive_path, csv_filename) pairs, newest
              archive_path first (same order as DuckDB's `pending_archive_files.sql`)
            - stores those `csv_filename`s in temp view `<model>__pending_files` (so even a file
              that yields 0 rows is recorded as processed once the MERGE commits)
            - creates `<model>__stage_<run> (<cols>, `_fname` STRING) USING iceberg`
            - groups pending files by subfolder and creates one 140-column padded STRING CSV temp
              view per subfolder (`mode 'PERMISSIVE'`, `header 'true'`) over an explicit brace glob,
              then `INSERT INTO <stage>` with `input_file_name() AS _fname` and `filter_sql`
       3. model body: `SELECT <casts> FROM {{ sail_stage_relation() }}`
       4. post_hook `sail_record_and_drop_stage()`:
            - appends `<model>__pending_files` into `landing.processed_files`
            - `DROP TABLE IF EXISTS <model>__stage_<run> PURGE`

     The stage is a real Iceberg table (not a temp view) because MERGE refuses non-deterministic
     `input_file_name()` in its source subquery. --#}

{% macro sail_processed_files_reset(model_name) -%}
COALESCE((SELECT MAX(processed_at) FROM {{ ref('processed_files') }}
          WHERE model = '{{ model_name }}' AND csv_filename IS NULL),
         TIMESTAMP '1900-01-01 00:00:00')
{%- endmacro %}


{% macro sail_pending_filter(source_type) -%}
{%- set source_types = [source_type] if source_type is string else source_type -%}
FROM {{ archive_log() }} l
WHERE l.csv_filename IS NOT NULL
  AND l.source_type IN ('{{ source_types | join("', '") }}')
  AND NOT EXISTS (
    SELECT 1 FROM {{ ref('processed_files') }} p
    WHERE p.model = '{{ this.identifier }}'
      AND p.csv_filename = l.csv_filename
      AND p.processed_at > {{ sail_processed_files_reset(this.identifier) }}
  )
{%- endmacro %}


{% macro sail_has_pending_files(source_type) -%}
  {%- if execute and flags.WHICH in ('run', 'build', 'retry') -%}
    {%- set res = run_query('SELECT COUNT(*) ' ~ sail_pending_filter(source_type)) -%}
    {{ return((res and res.rows[0][0] > 0) or load_relation(this) is none) }}
  {%- else -%}
    {{ return(true) }}
  {%- endif -%}
{%- endmacro %}


{% macro sail_stage_relation() -%}
  {{ return(this.incorporate(path={'identifier': this.identifier ~ '__stage_' ~ invocation_id[:8]})) }}
{%- endmacro %}


{% macro sail_pending_files_view() -%}
  {{ return(this.identifier ~ '__pending_files_' ~ invocation_id[:8]) }}
{%- endmacro %}


{% macro sail_csv_schema(cols) -%}
  {%- set parts = [] -%}
  {%- for c in cols %}{% do parts.append('`' ~ c ~ '` STRING') %}{% endfor -%}
  {{ return(parts | join(', ')) }}
{%- endmacro %}


{#-- Padded to 140 STRING columns: Sail's CSV reader refuses a row wider than the schema
     ("incorrect number of fields"). Pad columns never leave the raw temp view. --#}
{% macro sail_csv_view_schema(cols) -%}
  {%- set pads = [] -%}
  {%- for i in range(cols | length, 140) %}{% do pads.append('`_pad_' ~ i ~ '` STRING') %}{% endfor -%}
  {{ return(([sail_csv_schema(cols)] + pads) | join(', ')) }}
{%- endmacro %}


{% macro sail_stage_table(record, source_type, cols, filter_sql) -%}
  {%- if not execute -%}{{ return('SELECT 1') }}{%- endif -%}
  {%- set process_limit = env_var('process_limit', '1000') | int -%}
  {%- set q -%}
    SELECT archive_path, MAX(csv_filename) AS csv_filename
    FROM (
      SELECT DISTINCT l.archive_path, l.csv_filename
      {{ sail_pending_filter(source_type) }}
    ) t
    GROUP BY archive_path
    ORDER BY archive_path DESC
    LIMIT {{ process_limit }}
  {%- endset -%}
  {%- set rows = run_query(q).rows -%}
  {%- set stage = sail_stage_relation() -%}
  {%- set pview = sail_pending_files_view() -%}

  {%- set fmt = config.get('file_format', 'iceberg') -%}
  {%- do run_query('DROP TABLE IF EXISTS ' ~ stage ~ ' PURGE') -%}
  {%- do run_query('CREATE TABLE ' ~ stage ~ ' (' ~ sail_csv_schema(cols) ~ ', `_fname` STRING) USING ' ~ fmt) -%}

  {%- if rows | length == 0 -%}
    {%- do run_query('CREATE OR REPLACE TEMPORARY VIEW ' ~ pview ~ ' AS SELECT CAST(NULL AS STRING) AS csv_filename WHERE FALSE') -%}
    SELECT 1
  {%- else -%}
    {#- Record all batch csv_filenames in a temp view for the post-hook. -#}
    {%- set fn_vals = [] -%}
    {%- set by_folder = {} -%}
    {%- for row in rows -%}
      {%- set ap = row[0] -%}
      {%- set fn = row[1] -%}
      {%- do fn_vals.append("('" ~ (fn | replace("'", "''")) ~ "')") -%}
      {%- set parts = ap.lstrip('/').split('/') -%}
      {%- set folder = parts[:-1] | join('/') -%}
      {%- set name = parts[-1] -%}
      {%- if folder not in by_folder -%}
        {%- do by_folder.update({folder: []}) -%}
      {%- endif -%}
      {%- do by_folder[folder].append(name) -%}
    {%- endfor -%}
    {%- do run_query('CREATE OR REPLACE TEMPORARY VIEW ' ~ pview ~ ' AS SELECT col1 AS csv_filename FROM VALUES ' ~ fn_vals | join(', ')) -%}

    {%- set base = get_csv_archive_path() -%}
    {%- set col_list = [] -%}
    {%- for c in cols %}{% do col_list.append('`' ~ c ~ '`') %}{% endfor -%}
    {%- for folder, names in by_folder.items() -%}
      {%- set prefix = base ~ ('/' ~ folder if folder else '') -%}
      {%- if names | length == 1 -%}
        {%- set path = prefix ~ '/' ~ names[0] -%}
      {%- else -%}
        {%- set path = prefix ~ '/{' ~ names | join(',') ~ '}' -%}
      {%- endif -%}
      {%- set raw_view = 'raw_' ~ record ~ '_' ~ loop.index -%}
      {%- do run_query(
        'CREATE OR REPLACE TEMPORARY VIEW ' ~ raw_view ~ ' (' ~ sail_csv_view_schema(cols) ~ ') '
        ~ "USING csv OPTIONS (path '" ~ path ~ "', header 'true', mode 'PERMISSIVE')"
      ) -%}
      {%- do run_query(
        'INSERT INTO ' ~ stage ~ ' SELECT ' ~ col_list | join(', ') ~ ', input_file_name() AS _fname '
        ~ 'FROM ' ~ raw_view ~ ' WHERE ' ~ filter_sql
      ) -%}
    {%- endfor -%}
    SELECT 1
  {%- endif -%}
{%- endmacro %}


{% macro sail_record_and_drop_stage() -%}
  {%- if not execute -%}{{ return('SELECT 1') }}{%- endif -%}
  {%- set stage = sail_stage_relation() -%}
  {%- set pview = sail_pending_files_view() -%}
  {%- set cnt = run_query('SELECT COUNT(*) FROM ' ~ pview).rows[0][0] -%}
  {%- if cnt and cnt > 0 -%}
    {%- do run_query(
      'INSERT INTO ' ~ ref('processed_files') ~ ' (model, csv_filename, processed_at) '
      ~ "SELECT '" ~ this.identifier ~ "', csv_filename, current_timestamp() FROM " ~ pview
    ) -%}
  {%- endif -%}
  DROP TABLE IF EXISTS {{ stage }} PURGE
{%- endmacro %}


{#-- Register a reference CSV under Files/csv/duid/<file_name>.csv as a temp view.
     When `optional=true` (MMSDM tables that may not exist on a brand-new lakehouse), falls back
     to an empty typed view with `columns` if the file cannot be opened. --#}
{% macro sail_register_reference_view(view_name, file_name, columns=none, infer_schema=false, optional=false) -%}
  {%- if not execute -%}{{ return('SELECT 1') }}{%- endif -%}
  {%- set path = get_csv_archive_path() ~ '/duid/' ~ file_name ~ '.csv' -%}
  {%- set opts = "path '" ~ path ~ "', header 'true'" ~ (", inferSchema 'true'" if infer_schema else "") -%}
  {%- if optional -%}
    {%- set exists = true -%}
    {%- set check = run_query("SELECT COUNT(*) FROM " ~ archive_log() ~ " WHERE archive_path = '/duid/" ~ file_name ~ ".csv'") -%}
    {%- if not check or check.rows[0][0] == 0 -%}
      {%- set exists = false -%}
    {%- endif -%}
    {%- if not exists -%}
      {%- do log(file_name ~ ".csv is not there yet: read as no rows (" ~ this.identifier ~ ")", info=true) -%}
      {%- set empty_cols = [] -%}
      {%- for c in columns %}{% do empty_cols.append('CAST(NULL AS STRING) AS `' ~ c ~ '`') %}{% endfor -%}
      CREATE OR REPLACE TEMPORARY VIEW {{ view_name }} AS SELECT {{ empty_cols | join(', ') }} WHERE FALSE
    {%- else -%}
      CREATE OR REPLACE TEMPORARY VIEW {{ view_name }} USING csv OPTIONS ({{ opts }})
    {%- endif -%}
  {%- else -%}
    CREATE OR REPLACE TEMPORARY VIEW {{ view_name }} USING csv OPTIONS ({{ opts }})
  {%- endif -%}
{%- endmacro %}
