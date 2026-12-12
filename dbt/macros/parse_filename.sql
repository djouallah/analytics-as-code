{% macro parse_filename(filepath) %}
  {%- if target.type == 'spark' -%}
    substring_index(element_at(split({{ filepath }}, '/'), -1), '.', 1)
  {%- else -%}
    split_part(split_part({{ filepath }}, '/', -1), '.', 1)
  {%- endif -%}
{% endmacro %}
