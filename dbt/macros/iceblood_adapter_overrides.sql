{% materialization incremental, adapter='iceblood' %}
  {% if nothing_to_do_marker() in compiled_code and is_incremental() %}
    {% do store_raw_result('main', message='nothing to do', code='SKIP', rows_affected=0) %}
    {{ return({'relations': [this.incorporate(type='table')]}) }}
  {% endif %}
  {{ return(dbt_iceblood.materialization_incremental_iceblood()) }}
{% endmaterialization %}

{# Iceblood's default merge updates every match. Use the models' explicit clauses instead. #}
{% macro iceblood__get_incremental_merge_sql(args) %}
  {% set clauses = config.require('merge_clauses') %}
  MERGE INTO {{ args.target_relation }} AS DBT_INTERNAL_DEST
  USING {{ args.temp_relation }} AS DBT_INTERNAL_SOURCE
  ON {% for key in args.unique_key %}
    DBT_INTERNAL_DEST.{{ key }} = DBT_INTERNAL_SOURCE.{{ key }}{{ ' AND' if not loop.last }}
  {% endfor %}
  {% for clause in clauses.when_matched %}
    {% if clause.action == 'update' %}
      WHEN MATCHED AND ({{ clause.condition | join(' AND ') }}) THEN UPDATE SET *
    {% elif clause.action != 'do_nothing' %}
      {{ exceptions.raise_compiler_error('Unsupported Iceblood merge action: ' ~ clause.action) }}
    {% endif %}
  {% endfor %}
  WHEN NOT MATCHED THEN INSERT BY NAME
  {% for clause in clauses.get('when_not_matched', []) if clause.by == 'source' %}
    WHEN NOT MATCHED BY SOURCE AND ({{ clause.condition }}) THEN DELETE
  {% endfor %}
{% endmacro %}

{# dbt-duckdb resolves external_location itself; Iceblood returns a catalog relation. #}
{% macro archive_source(group, name) -%}
  {% set relation = source(group, name) %}
  {% if target.type != 'iceblood' or not execute %}
    {{ return(relation) }}
  {% endif %}
  {% set location = graph.sources['source.' ~ project_name ~ '.' ~ group ~ '.' ~ name].config.meta.external_location %}
  {% if group == 'aemo' %}
    {{ return(location) }}
  {% endif %}
  {{ return("'" ~ location.replace('{name}', name).replace("'", "''") ~ "'") }}
{%- endmacro %}

{# AEMO files mix record types. Iceblood needs space for the widest row. #}
{% macro iceblood_padding(width) -%}
  {% if target.type == 'iceblood' %}
    {% for i in range(width, 130) %}, 'pad_{{ i }}': 'VARCHAR'{% endfor %}
  {% endif %}
{%- endmacro %}
