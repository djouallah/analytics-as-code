{#-- How the Polars tree's landing fact and dimension models read archived CSVs from OneLake Files/.
     Ported from djouallah/lakehouse_benchmark (workload/macros/polars_read_csv.sql) and adapted to
     this repo's `Files/csv_archive_log.parquet` + `landing.processed_files` watermark and
     multi-folder `.CSV.gz` feeds.

     Because dbt-polars refuses SQL hooks (pre_hook/post_hook), pending files are resolved at
     compile time via `run_query`, read in ONE Polars SQL `read_csv([...])` call, and logged as
     a JSON marker (`{"polars_batch": ...}`) that `dbt/runners/run_polars.py` appends to
     `landing.processed_files` for every landing fact that succeeds. --#}

{% macro polars_processed_files_reset(model_name) -%}
COALESCE((SELECT MAX(processed_at) FROM {{ ref('processed_files') }}
          WHERE model = '{{ model_name }}' AND csv_filename IS NULL),
         CAST('1900-01-01 00:00:00+00' AS TIMESTAMPTZ))
{%- endmacro %}


{% macro polars_pending_files(source_type) -%}
  {%- if not (execute and flags.WHICH in ('run', 'build', 'retry')) -%}
    {{ return(none) }}
  {%- endif -%}
  {%- set source_types = [source_type] if source_type is string else source_type -%}
  {%- set process_limit = env_var('process_limit', '1000') | int -%}
  {%- set q -%}
    SELECT archive_path, MAX(csv_filename) AS csv_filename
    FROM (
      SELECT DISTINCT l.archive_path, l.csv_filename
      FROM {{ archive_log() }} l
      WHERE l.csv_filename IS NOT NULL
        AND l.source_type IN ('{{ source_types | join("', '") }}')
        AND NOT EXISTS (
          SELECT 1 FROM {{ ref('processed_files') }} p
          WHERE p.model = '{{ this.identifier }}'
            AND p.csv_filename = l.csv_filename
            AND p.processed_at > {{ polars_processed_files_reset(this.identifier) }}
        )
    ) t
    GROUP BY archive_path
    ORDER BY archive_path DESC
    LIMIT {{ process_limit }}
  {%- endset -%}
  {%- set rows = run_query(q).rows -%}
  {%- set paths = [] -%}
  {%- set filenames = [] -%}
  {%- for row in rows -%}
    {%- do paths.append(row[0]) -%}
    {%- do filenames.append(row[1]) -%}
  {%- endfor -%}
  {%- if filenames | length > 0 -%}
    {%- do log('{"polars_batch": ' ~ tojson({'model': this.identifier, 'files': filenames}) ~ '}', info=True) -%}
  {%- endif -%}
  {{ return(paths) }}
{%- endmacro %}


{#-- Single Polars SQL read_csv() over the explicit list of archive_paths (relative to
     Files/csv, e.g. '/daily/PUBLIC_DAILY_....CSV.gz'). Handles multi-folder feeds in one scan
     and auto-decompresses .gz files. --#}
{% macro polars_read_csv(paths, cols) -%}
  {%- set base = get_csv_archive_path() -%}
  {%- if paths is none -%}
    {%- set source = "'" ~ base ~ "/placeholder.CSV.gz'" -%}
  {%- else -%}
    {%- set quoted = [] -%}
    {%- for ap in paths %}{% do quoted.append("'" ~ base ~ ap ~ "'") %}{% endfor -%}
    {%- set source = '[' ~ (quoted | join(', ')) ~ ']' -%}
  {%- endif -%}
  read_csv({{ source }},
    has_header => false,
    skip_rows => 1,
    schema => { {%- for name in cols %}'{{ name }}': 'VARCHAR'{{ ", " if not loop.last }}{% endfor -%} },
    missing_columns => 'insert',
    truncate_ragged_lines => true,
    extra_columns => 'ignore',
    include_file_paths => 'filename')
{%- endmacro %}


{#-- Read a reference CSV from Files/csv/duid/<file_name>.csv, with optional missing-file empty
     fallback for MMSDM tables on a brand-new lakehouse. --#}
{% macro polars_read_reference(file_name, columns=none, infer_schema=false, optional=false) -%}
  {%- set path = get_csv_archive_path() ~ '/duid/' ~ file_name ~ '.csv' -%}
  {%- set missing = false -%}
  {%- if optional and execute and flags.WHICH in ('run', 'build', 'retry') -%}
    {%- set check = run_query("SELECT COUNT(*) FROM " ~ archive_log() ~ " WHERE archive_path = '/duid/" ~ file_name ~ ".csv'") -%}
    {%- if not check or check.rows[0][0] == 0 -%}
      {%- set missing = true -%}
      {%- do log(file_name ~ ".csv is not there yet: read as no rows (" ~ this.identifier ~ ")", info=true) -%}
    {%- endif -%}
  {%- endif -%}
  {%- if missing -%}
    (SELECT {% for c in columns %}CAST(NULL AS VARCHAR) AS "{{ c }}"{{ ", " if not loop.last }}{% endfor %} WHERE FALSE)
  {%- elif infer_schema -%}
    read_csv('{{ path }}')
  {%- else -%}
    read_csv('{{ path }}', infer_schema_length => 0)
  {%- endif -%}
{%- endmacro %}
