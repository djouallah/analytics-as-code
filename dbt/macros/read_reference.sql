{#-- A reference file of Files/csv/duid/ (source duid_reference) read as text, or no rows with
     the given columns while the file is not there: the MMSDM tables (genunits, dualloc,
     interconnector) come from nemweb, and a new lakehouse whose first downloads failed has
     no previous copy to keep (ingestion/ingest.py). The run logs this. dim_duid updates changed
     rows on the next run once reference files arrive; dim_interconnector is insert-only. --#}
{% macro read_reference(name, columns) -%}
{%- set path = archive_source('duid_reference', name) -%}
{%- if execute and flags.WHICH in ('run', 'build', 'retry')
      and run_query("SELECT count(*) FROM glob(" ~ path ~ ")").columns[0].values()[0] == 0 -%}
  {{- log(name ~ ".csv is not there yet: read as no rows (" ~ this.identifier ~ ")", info=true) -}}
(SELECT {% for c in columns %}NULL::VARCHAR AS {{ c }}{{ ", " if not loop.last }}{% endfor %} WHERE FALSE)
{%- else -%}
read_csv({{ path }}, all_varchar = true)
{%- endif -%}
{%- endmacro %}
