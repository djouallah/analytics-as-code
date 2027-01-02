{#-- Pure-SQL Iceberg table maintenance on Iceblood or DuckDB.
     Compacts small data files (>= min_input_files, target_mb MiB) and expires snapshots older
     than `expire_days` (keeping the latest snapshot and deleting freed files via DuckDB
     iceberg core_nightly). Zero Python required when invoked via the dbt v2 Rust binary.

     Usage:
       dbt run-operation maintain_tables --target v2 --project-dir dbt --profiles-dir dbt
       dbt run-operation maintain_tables --args '{expire_days: 1, tables: ["landing.processed_files"]}' --target v2 ... --#}

{% macro maintain_tables(expire_days=1, target_mb=128, min_input_files=5, tables=none) %}
  {%- set default_tables = [
      'landing.processed_files',
      'landing.fct_price_today',
      'landing.fct_scada_today',
      'landing.fct_interconnector_today',
      'landing.fct_regionsum_today',
      'landing.fct_rooftop_pv',
      'mart.dim_calendar',
      'mart.dim_duid',
      'landing.fct_price',
      'landing.fct_scada',
      'mart.dim_region',
      'mart.dim_time',
      'mart.dim_interconnector',
      'mart.fct_region',
      'mart.fct_rooftop',
      'mart.fct_interconnector',
      'mart.fct_curtailment',
      'mart.fct_curtailment_region',
      'mart.fct_region_daily',
      'mart.fct_summary_daily',
      'mart.dim_month',
      'mart.fct_summary_hourly',
      'mart.fct_region_hourly',
      'mart.fct_summary',
  ] -%}
  {%- set todo = tables if tables is not none else default_tables -%}
  {%- set target_bytes = (target_mb | int) * 1024 * 1024 -%}

  {%- for tbl in todo if tbl not in default_tables -%}
    {{ exceptions.raise_compiler_error("Unknown maintenance table: " ~ tbl) }}
  {%- endfor -%}
  {%- if target.type == 'iceblood' -%}
    {%- do log("maintain_tables: iceblood " ~ run_query("SELECT version()").rows[0][0] ~ " (" ~ todo | length ~ " tables)", info=True) -%}
  {%- else -%}
    {%- set ver = run_query("SELECT version(), (SELECT extension_version FROM duckdb_extensions() WHERE extension_name = 'iceberg')").rows[0] -%}
    {%- do log("maintain_tables: duckdb " ~ ver[0] ~ ", iceberg extension " ~ ver[1] ~ " (" ~ todo | length ~ " tables)", info=True) -%}
  {%- endif -%}

  {%- set cutoff = run_query("SELECT strftime(now() - INTERVAL " ~ (expire_days | int) ~ " DAY, '%Y-%m-%d %H:%M:%S')").rows[0][0] -%}
  {%- do log("maintain_tables: compact >= " ~ min_input_files ~ " files -> " ~ target_mb ~ " MiB; expire snapshots older than " ~ cutoff ~ " UTC", info=True) -%}

  {%- for tbl in todo -%}
    {%- set t0 = modules.datetime.datetime.now() -%}
    {%- if target.type == 'iceblood' -%}
      {#-- Until nicosuave/iceblood#2296 is fixed: compaction that copies column chunks fails on
           files in an object store. A table with this property is encoded in full instead. --#}
      {%- do run_query(
        "ALTER TABLE " ~ tbl ~ " SET TBLPROPERTIES ('write.parquet.row-group-limit' = '1048576')"
      ) -%}
      {%- do run_query(
        "CALL system.rewrite_data_files(table => '" ~ tbl ~ "', options => map("
        ~ "'target-file-size-bytes', '" ~ target_bytes ~ "', 'min-input-files', '" ~ (min_input_files | int) ~ "'))"
      ) -%}
      {%- do run_query(
        "CALL system.expire_snapshots(table => '" ~ tbl ~ "', older_than => TIMESTAMP '" ~ cutoff ~ "', retain_last => 1)"
      ) -%}
    {%- else -%}
    {%- set fqn = 'iceberg_catalog.' ~ tbl -%}
    {%- do run_query(
          "CALL iceberg_rewrite_data_files('" ~ fqn ~ "', "
          ~ "target_file_size_bytes => " ~ target_bytes ~ ", "
          ~ "min_input_files => " ~ (min_input_files | int) ~ ")"
        ) -%}
    {%- do run_query(
          "CALL iceberg_expire_snapshots(" ~ fqn ~ ", "
          ~ "older_than => TIMESTAMP '" ~ cutoff ~ "', "
          ~ "retain_last => 1)"
        ) -%}
    {%- endif -%}
    {%- set secs = (modules.datetime.datetime.now() - t0).total_seconds() -%}
    {%- do log("[" ~ loop.index ~ "/" ~ todo | length ~ "] " ~ tbl ~ " maintained in " ~ "%.1f" | format(secs) ~ "s", info=True) -%}
  {%- endfor -%}
{% endmacro %}
