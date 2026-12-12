{#-- Incremental materialization override for the Polars (`type: polars`) target: dbt-polars
     0.6.1's materialization with the same `nothing_to_do_marker()` short-circuit as
     macros/nothing_to_do.sql and macros/sail_adapter_overrides.sql, so a model that knows at
     compile time it has nothing to write skips Polars execution and Iceberg commits entirely. --#}

{% materialization incremental, adapter='polars', supported_languages=['sql', 'python'] %}
  {%- do adapter.store_source_configs(graph) -%}
  {%- set existing_relation = load_relation(this) -%}
  {%- set target_relation = this.incorporate(type='table') -%}
  {%- set full_refresh_mode = (should_full_refresh()) -%}
  {%- set language = model['language'] -%}
  {%- set partition_by = config.get('partition_by') -%}

  {#-- Added (macros/polars_adapter_overrides.sql): nothing to write, nothing sent. --#}
  {%- if existing_relation is not none and not full_refresh_mode
        and nothing_to_do_marker() in (compiled_code or '') -%}
    {%- do log(this.identifier ~ ": nothing to do, no statement sent", info=True) -%}
    {%- do store_raw_result('main', message='nothing to do', code='SKIP', rows_affected=0) -%}
    {{ return({'relations': [target_relation]}) }}
  {%- endif -%}
  {#-- End of the added block; the rest is dbt-polars 0.6.1's. --#}

  {{ run_hooks(pre_hooks, inside_transaction=False) }}
  {{ run_hooks(pre_hooks, inside_transaction=True) }}
  {% do apply_grants(target_relation, config.get('grants'), should_revoke=False) %}
  {{ polars_warn_unenforced_constraints() }}
  {% do adapter.polars_raise_on_unknown_model_config(target_relation, model) %}

  {% if language == 'python' %}
    {% do model.update({'polars_incremental_write': existing_relation is not none and not full_refresh_mode}) %}
    {% call statement('main', language='python') -%}
      {{ compiled_code }}
    {%- endcall %}
  {% else %}
    {% if existing_relation is none or full_refresh_mode %}
      {%- do adapter.polars_execute_model(target_relation, sql, model['extra_ctes'], partition_by, model.get('config', {}), model) -%}
    {% else %}
      {%- set unique_key = config.get('unique_key') -%}
      {%- set strategy = config.get('incremental_strategy') or (unique_key and 'merge') or 'append' -%}
      {%- set on_schema_change = config.get('on_schema_change') or 'ignore' -%}
      {%- set merge_update_columns = config.get('merge_update_columns') -%}
      {%- set merge_exclude_columns = config.get('merge_exclude_columns') -%}
      {%- set incremental_predicates = config.get('predicates') or config.get('incremental_predicates') -%}
      {%- do adapter.polars_execute_incremental_model(target_relation, sql, unique_key, strategy, on_schema_change, merge_update_columns, merge_exclude_columns, incremental_predicates, model['extra_ctes'], partition_by, model.get('config', {}), model) -%}
    {% endif %}
    {% call noop_statement('main', 'OK') -%}
      {{ sql }}
    {%- endcall %}
  {% endif %}

  {{ run_hooks(post_hooks, inside_transaction=True) }}
  {{ run_hooks(post_hooks, inside_transaction=False) }}

  {% do persist_docs(target_relation, model) %}

  {{ return({'relations': [target_relation]}) }}
{% endmaterialization %}
