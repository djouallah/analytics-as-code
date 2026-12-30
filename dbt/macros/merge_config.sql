{# Fusion validates model configs even for tests and maintenance. Only the Python
   adapters run these models and understand their merge clauses. #}
{% macro merge_config(merge_clauses) %}
  {% if target.name != 'v2' %}
    {% do kwargs.update({'merge_clauses': merge_clauses}) %}
  {% endif %}
  {{ return(kwargs) }}
{% endmacro %}
