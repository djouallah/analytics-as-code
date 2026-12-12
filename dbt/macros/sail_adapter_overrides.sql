{#-- Adapter overrides for the Sail (`type: spark`, `method: session`) target on OneLake Iceberg.
     All macros here are prefixed `spark__` or scoped to `adapter='spark'` so DuckDB targets are
     completely unaffected.

     1. incremental materialization (`adapter='spark'`): dbt-spark 1.11.1's materialization with the
        same `nothing_to_do_marker()` short-circuit as macros/nothing_to_do.sql, so a model that
        knows at compile time it has nothing to write skips pre-hooks, temp views, merges and
        post-hooks.
     2. spark__create_table_as: non-staged Iceberg CTAS (temp view -> DESCRIBE -> DROP -> CREATE
        TABLE ... USING iceberg -> INSERT INTO), because OneLake Iceberg rejects staged creates
        (`stage-create=true` -> 400 Malformed request). Ported from
        djouallah/lakehouse_benchmark (workload/macros/gluten_create_table_as.sql).
     3. spark__get_merge_sql: honors this repo's `merge_clauses` config (insert-only `do_nothing`,
        conditional `update`, `when_not_matched` `by: source` `delete`) AND injects dynamic
        Iceberg pruning predicates (`file` / `DATE` / `date` literals from the batch) so MERGE
        only touches target files this batch can match, skipping empty batches completely. --#}

{% materialization incremental, adapter='spark', supported_languages=['sql', 'python'] -%}

  {%- set raw_file_format = config.get('file_format', default='parquet') -%}
  {%- set raw_strategy = config.get('incremental_strategy') or 'append' -%}
  {%- set grant_config = config.get('grants') -%}

  {%- set file_format = dbt_spark_validate_get_file_format(raw_file_format) -%}
  {%- set strategy = dbt_spark_validate_get_incremental_strategy(raw_strategy, file_format) -%}

  {%- set unique_key = config.get('unique_key', none) -%}
  {%- set partition_by = config.get('partition_by', none) -%}
  {%- set language = model['language'] -%}
  {%- set full_refresh_mode = should_full_refresh() -%}
  {%- set on_schema_change = incremental_validate_on_schema_change(config.get('on_schema_change'), default='ignore') -%}
  {%- set incremental_predicates = config.get('predicates', none) or config.get('incremental_predicates', none) -%}
  {%- set target_relation = this -%}
  {%- set existing_relation = load_relation(this) -%}
  {%- set tmp_relation = this.incorporate(path={"identifier": this.identifier ~ '__dbt_tmp'}) -%}

  {#-- Added (macros/sail_adapter_overrides.sql): nothing to write, nothing sent. --#}
  {%- if existing_relation is not none and not should_full_refresh()
        and nothing_to_do_marker() in (compiled_code or '') -%}
    {%- do log(this.identifier ~ ": nothing to do, no statement sent", info=True) -%}
    {%- do store_raw_result('main', message='nothing to do', code='SKIP', rows_affected=0) -%}
    {{ return({'relations': [target_relation]}) }}
  {%- endif -%}
  {#-- End of the added block; the rest is dbt-spark 1.11.1's. --#}

  {%- if language == 'sql' -%}
    {%- set tmp_relation = tmp_relation.include(database=false, schema=false) -%}
  {%- endif -%}

  {%- if strategy in ['insert_overwrite', 'microbatch'] and partition_by -%}
    {%- call statement() -%}
      set spark.sql.sources.partitionOverwriteMode = DYNAMIC
    {%- endcall -%}
  {%- endif -%}

  {{ run_hooks(pre_hooks) }}

  {%- if existing_relation is none -%}
    {%- call statement('main', language=language) -%}
      {{ create_table_as(False, target_relation, compiled_code, language) }}
    {%- endcall -%}
    {% do persist_constraints(target_relation, model) %}
  {%- elif existing_relation.is_view or should_full_refresh() -%}
    {% set is_delta = (file_format == 'delta' and existing_relation.is_delta) %}
    {% if not is_delta %}
      {% do adapter.drop_relation(existing_relation) %}
    {% endif %}
    {%- call statement('main', language=language) -%}
      {{ create_table_as(False, target_relation, compiled_code, language) }}
    {%- endcall -%}
    {% do persist_constraints(target_relation, model) %}
  {%- else -%}
    {%- call statement('create_tmp_relation', language=language) -%}
      {{ create_table_as(True, tmp_relation, compiled_code, language) }}
    {%- endcall -%}
    {%- do process_schema_changes(on_schema_change, tmp_relation, existing_relation) -%}
    {%- call statement('main') -%}
      {{ dbt_spark_get_incremental_sql(strategy, tmp_relation, target_relation, existing_relation, unique_key, incremental_predicates) }}
    {%- endcall -%}
    {%- if language == 'python' -%}
      {% call statement('drop_relation') -%}
        drop table if exists {{ tmp_relation }}
      {%- endcall %}
    {%- endif -%}
  {%- endif -%}

  {% set should_revoke = should_revoke(existing_relation, full_refresh_mode) %}
  {% do apply_grants(target_relation, grant_config, should_revoke=should_revoke) %}

  {% do persist_docs(target_relation, model) %}

  {{ run_hooks(post_hooks) }}

  {{ return({'relations': [target_relation]}) }}

{%- endmaterialization %}


{% macro spark__create_table_as(temporary, relation, compiled_code, language='sql') -%}
  {%- if temporary -%}
    {{ return(create_temporary_view(relation, compiled_code)) }}
  {%- endif -%}
  {%- set fmt = config.get('file_format', validator=validation.any[basestring]) -%}
  {%- if language != 'sql' or fmt not in ('iceberg', 'delta') -%}
    {{ exceptions.raise_compiler_error("sail_adapter_overrides: only SQL Iceberg/Delta tables, not " ~ relation) }}
  {%- endif -%}
  {%- if fmt == 'delta' -%}
    create or replace table {{ relation }}
    using delta
    as
    {{ compiled_code }}
  {%- else -%}
  {%- set view = relation.identifier ~ '__dbt_ctas' -%}
  {%- do run_query('create or replace temporary view ' ~ view ~ ' as\n' ~ compiled_code) -%}
  {%- set columns = [] -%}
  {%- for row in run_query('describe ' ~ view) -%}
    {%- if row[0] and not row[0].startswith('#') -%}
      {%- do columns.append('`' ~ row[0] ~ '` ' ~ row[1]) -%}
    {%- endif -%}
  {%- endfor -%}
  {%- do run_query('drop table if exists ' ~ relation) -%}
  {%- do run_query('create table ' ~ relation ~ ' (' ~ columns | join(', ') ~ ') using iceberg') -%}
  insert into {{ relation }} select * from {{ view }}
  {%- endif -%}
{%- endmacro %}


{#-- Extract literal pruning predicates (`file`, `DATE`/`date`) from the merge source batch at
     run time so Iceberg skips unrelated target files. Returns `none` when the batch is empty
     (unless a `when_not_matched` `by: source` delete clause is configured, e.g.
     fct_curtailment_region, which still needs to run even on an empty batch). --#}
{% macro sail_merge_prune_predicates(source, allow_empty=false) %}
  {%- if not execute -%}{{ return([]) }}{%- endif -%}
  {%- set key = config.get('unique_key') -%}
  {%- set keys = [key] if key is string else (key or []) -%}
  {%- set keys_lower = keys | map('lower') | list -%}
  {%- set col = (['file', 'date'] | select('in', keys) | list | first) -%}
  {%- if not col -%}
    {%- if not allow_empty and run_query('SELECT 1 FROM ' ~ source ~ ' LIMIT 1').rows | length == 0 -%}
      {{ return(none) }}
    {%- endif -%}
    {{ return([]) }}
  {%- endif -%}
  {#- Landing facts key on (file, ..., SETTLEMENTDATE/INTERVAL_DATETIME, ...) and also carry DATE.
      Iceberg truncates string bounds to 16 chars (PUBLIC_DAILY_20...), so `file` alone cannot
      prune; DATE bounds are exact and never truncated. -#}
  {%- set with_date = col == 'file' and ('settlementdate' in keys_lower or 'interval_datetime' in keys_lower) -%}
  {%- set rows = run_query('SELECT DISTINCT ' ~ col ~ (', DATE' if with_date else '') ~ ' FROM ' ~ source).rows -%}
  {%- if rows | length == 0 -%}
    {{ return([] if allow_empty else none) }}
  {%- endif -%}
  {%- set literals = [] -%}
  {%- set dates = [] -%}
  {%- for row in rows -%}
    {%- set v = row[0] -%}
    {%- if v is none -%}
    {%- elif v is string -%}
      {%- set lit = "'" ~ v | replace("'", "''") ~ "'" -%}
      {%- if lit not in literals %}{% do literals.append(lit) %}{% endif -%}
    {%- else -%}
      {%- set lit = "DATE '" ~ (v | string)[:10] ~ "'" -%}
      {%- if lit not in literals %}{% do literals.append(lit) %}{% endif -%}
    {%- endif -%}
    {%- if with_date and row[1] is not none -%}
      {%- set d = "DATE '" ~ (row[1] | string)[:10] ~ "'" -%}
      {%- if d not in dates %}{% do dates.append(d) %}{% endif -%}
    {%- endif -%}
  {%- endfor -%}
  {%- if literals | length == 0 -%}{{ return([]) }}{%- endif -%}
  {#- Cap literal IN-lists so huge backfills fall back to MIN..MAX instead of a giant SQL AST. -#}
  {%- set predicates = [] -%}
  {%- if literals | length <= 500 -%}
    {%- do predicates.append('DBT_INTERNAL_DEST.' ~ col ~ ' IN (' ~ literals | join(', ') ~ ')') -%}
  {%- endif -%}
  {%- if dates and dates | length <= 500 -%}
    {%- do predicates.append('DBT_INTERNAL_DEST.DATE IN (' ~ dates | join(', ') ~ ')') -%}
  {%- endif -%}
  {{ return(predicates) }}
{% endmacro %}


{% macro spark__get_merge_sql(target, source, unique_key, dest_columns, incremental_predicates) %}
  {%- set merge_clauses = config.get('merge_clauses') -%}
  {%- set has_by_source = false -%}
  {%- if merge_clauses and merge_clauses.get('when_not_matched') -%}
    {%- for c in merge_clauses.get('when_not_matched') -%}
      {%- if c.get('by') == 'source' -%}{%- set has_by_source = true -%}{%- endif -%}
    {%- endfor -%}
  {%- endif -%}

  {#- Prune target files unless a NOT MATCHED BY SOURCE delete needs to see all target rows. -#}
  {%- set prune = [] if has_by_source else sail_merge_prune_predicates(source, allow_empty=false) -%}
  {%- if prune is none -%}
    {%- do log(this.identifier ~ ': empty batch, merge skipped', info=True) -%}
    {{ return('select 1 where false') }}
  {%- endif -%}

  {%- set predicates = ([] if incremental_predicates is none else ([incremental_predicates] if incremental_predicates is string else [] + incremental_predicates)) + prune -%}
  {%- set dest_columns = adapter.get_columns_in_relation(target) -%}

  {%- if unique_key -%}
    {%- if unique_key is sequence and unique_key is not mapping and unique_key is not string -%}
      {%- for key in unique_key -%}
        {%- do predicates.append('DBT_INTERNAL_SOURCE.`' ~ key ~ '` = DBT_INTERNAL_DEST.`' ~ key ~ '`') -%}
      {%- endfor -%}
    {%- else -%}
      {%- do predicates.append('DBT_INTERNAL_SOURCE.`' ~ unique_key ~ '` = DBT_INTERNAL_DEST.`' ~ unique_key ~ '`') -%}
    {%- endif -%}
  {%- else -%}
    {%- do predicates.append('FALSE') -%}
  {%- endif -%}

  {%- set dest_col_names = dest_columns | map(attribute='name') | list -%}

  {{ sql_header if sql_header is not none }}

  merge into {{ target }} as DBT_INTERNAL_DEST
    using {{ source }} as DBT_INTERNAL_SOURCE
    on {{ predicates | join(' and ') }}
  {%- if merge_clauses %}
    {%- for clause in merge_clauses.get('when_matched', []) %}
      {%- if clause.get('action') == 'do_nothing' %}
        {#- Insert-only merge: omit WHEN MATCHED entirely so Sail does not rewrite matched rows. -#}
      {%- elif clause.get('action') == 'update' %}
        {%- set cond = clause.get('condition') %}
        {%- set cond_sql = (cond | join(' AND ')) if (cond is sequence and cond is not string) else cond %}
        when matched{% if cond_sql %} and ({{ cond_sql }}){% endif %} then update set
          {%- for col in dest_col_names %}
            DBT_INTERNAL_DEST.`{{ col }}` = DBT_INTERNAL_SOURCE.`{{ col }}`{{ "," if not loop.last }}
          {%- endfor %}
      {%- elif clause.get('action') == 'delete' %}
        {%- set cond = clause.get('condition') %}
        {%- set cond_sql = (cond | join(' AND ')) if (cond is sequence and cond is not string) else cond %}
        when matched{% if cond_sql %} and ({{ cond_sql }}){% endif %} then delete
      {%- endif %}
    {%- endfor %}
    {%- set not_matched = merge_clauses.get('when_not_matched') %}
    {%- if not_matched %}
      {%- for clause in not_matched %}
        {%- set cond = clause.get('condition') %}
        {%- set cond_sql = (cond | join(' AND ')) if (cond is sequence and cond is not string) else cond %}
        {%- if clause.get('by') == 'source' %}
          when not matched by source{% if cond_sql %} and ({{ cond_sql }}){% endif %} then {{ clause.get('action') }}
        {%- else %}
          when not matched{% if cond_sql %} and ({{ cond_sql }}){% endif %} then insert (
            {%- for col in dest_col_names %}`{{ col }}`{{ ", " if not loop.last }}{% endfor -%}
          ) values (
            {%- for col in dest_col_names %}DBT_INTERNAL_SOURCE.`{{ col }}`{{ ", " if not loop.last }}{% endfor -%}
          )
        {%- endif %}
      {%- endfor %}
    {%- else %}
      when not matched then insert (
        {%- for col in dest_col_names %}`{{ col }}`{{ ", " if not loop.last }}{% endfor -%}
      ) values (
        {%- for col in dest_col_names %}DBT_INTERNAL_SOURCE.`{{ col }}`{{ ", " if not loop.last }}{% endfor -%}
      )
    {%- endif %}
  {%- else %}
    when matched then update set *
    when not matched then insert *
  {%- endif %}
{% endmacro %}
