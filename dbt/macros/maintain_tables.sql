{#-- Pure-SQL Iceberg table maintenance on DuckDB (`dbt run-operation maintain_tables --target v2`).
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

  {%- set ver = run_query("SELECT version(), (SELECT extension_version FROM duckdb_extensions() WHERE extension_name = 'iceberg')").rows[0] -%}
  {%- do log("maintain_tables: duckdb " ~ ver[0] ~ ", iceberg extension " ~ ver[1] ~ " (" ~ todo | length ~ " tables)", info=True) -%}

  {%- set cutoff = run_query("SELECT strftime(now() - INTERVAL " ~ (expire_days | int) ~ " DAY, '%Y-%m-%d %H:%M:%S')").rows[0][0] -%}
  {%- do log("maintain_tables: compact >= " ~ min_input_files ~ " files -> " ~ target_mb ~ " MiB; expire snapshots older than " ~ cutoff ~ " UTC", info=True) -%}

  {%- for tbl in todo -%}
    {%- set fqn = 'iceberg_catalog.' ~ tbl -%}
    {%- set t0 = modules.datetime.datetime.now() -%}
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
    {%- set secs = (modules.datetime.datetime.now() - t0).total_seconds() -%}
    {%- do log("[" ~ loop.index ~ "/" ~ todo | length ~ "] " ~ tbl ~ " maintained in " ~ "%.1f" | format(secs) ~ "s", info=True) -%}
  {%- endfor -%}
{% endmacro %}
