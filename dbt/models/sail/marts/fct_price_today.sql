-- Intraday 5-minute DispatchIS PRICE (Sail): exact same Iceberg schema and grain as
-- dbt/models/duckdb/marts/fct_price_today.sql.
{%- set csv_cols = [
    'I', 'DISPATCH', 'PRICE', 'xx', 'SETTLEMENTDATE', 'RUNNO',
    'REGIONID', 'DISPATCHINTERVAL', 'INTERVENTION', 'RRP', 'EEP', 'ROP',
    'APCFLAG', 'MARKETSUSPENDEDFLAG', 'LASTCHANGED',
    'RAISE6SECRRP', 'RAISE6SECROP', 'RAISE6SECAPCFLAG',
    'RAISE60SECRRP', 'RAISE60SECROP', 'RAISE60SECAPCFLAG',
    'RAISE5MINRRP', 'RAISE5MINROP', 'RAISE5MINAPCFLAG',
    'RAISEREGRRP', 'RAISEREGROP', 'RAISEREGAPCFLAG',
    'LOWER6SECRRP', 'LOWER6SECROP', 'LOWER6SECAPCFLAG',
    'LOWER60SECRRP', 'LOWER60SECROP', 'LOWER60SECAPCFLAG',
    'LOWER5MINRRP', 'LOWER5MINROP', 'LOWER5MINAPCFLAG',
    'LOWERREGRRP', 'LOWERREGROP', 'LOWERREGAPCFLAG',
    'PRICE_STATUS',
    'PRE_AP_ENERGY_PRICE', 'PRE_AP_RAISE6_PRICE', 'PRE_AP_RAISE60_PRICE',
    'PRE_AP_RAISE5MIN_PRICE', 'PRE_AP_RAISEREG_PRICE', 'PRE_AP_LOWER6_PRICE',
    'PRE_AP_LOWER60_PRICE', 'PRE_AP_LOWER5MIN_PRICE', 'PRE_AP_LOWERREG_PRICE',
    'RAISE1SECRRP', 'RAISE1SECROP', 'RAISE1SECAPCFLAG',
    'LOWER1SECRRP', 'LOWER1SECROP', 'LOWER1SECAPCFLAG',
    'PRE_AP_RAISE1_PRICE', 'PRE_AP_LOWER1_PRICE',
    'CUMUL_PRE_AP_ENERGY_PRICE', 'CUMUL_PRE_AP_RAISE6_PRICE', 'CUMUL_PRE_AP_RAISE60_PRICE',
    'CUMUL_PRE_AP_RAISE5MIN_PRICE', 'CUMUL_PRE_AP_RAISEREG_PRICE', 'CUMUL_PRE_AP_LOWER6_PRICE',
    'CUMUL_PRE_AP_LOWER60_PRICE', 'CUMUL_PRE_AP_LOWER5MIN_PRICE', 'CUMUL_PRE_AP_LOWERREG_PRICE',
    'CUMUL_PRE_AP_RAISE1_PRICE', 'CUMUL_PRE_AP_LOWER1_PRICE',
    'OCD_STATUS', 'MII_STATUS'
] -%}
{%- set not_double = ['I', 'DISPATCH', 'PRICE', 'xx', 'SETTLEMENTDATE', 'REGIONID', 'LASTCHANGED', 'PRICE_STATUS', 'OCD_STATUS', 'MII_STATUS'] -%}

{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    merge_clauses={'when_matched': [{'action': 'do_nothing'}]},
    unique_key=['file', 'REGIONID', 'SETTLEMENTDATE', 'INTERVENTION'],
    pre_hook="{{ sail_stage_table('price_today', 'price_today', " ~ csv_cols ~ ", \"I = 'D' AND PRICE = 'PRICE'\") }}",
    post_hook="{{ sail_record_and_drop_stage() }}"
) }}

-- depends_on: {{ ref('stg_csv_archive_log') }}
-- depends_on: {{ ref('processed_files') }}

{% if sail_has_pending_files('price_today') %}
SELECT
  REGIONID,
  {%- for name in csv_cols if name not in not_double %}
  TRY_CAST(`{{ name }}` AS DOUBLE) AS `{{ name }}`,
  {%- endfor %}
  coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss')) AS SETTLEMENTDATE,
  CAST(coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss')) AS DATE) AS DATE,
  {{ parse_filename('_fname') }} AS file,
  CAST(YEAR(coalesce(try_to_timestamp(SETTLEMENTDATE, 'yyyy/MM/dd HH:mm:ss'), try_to_timestamp(SETTLEMENTDATE, 'yyyy-MM-dd HH:mm:ss'))) AS INT) AS YEAR
FROM {{ sail_stage_relation() }}
WHERE I = 'D' AND PRICE = 'PRICE'
{% else %}
{{ nothing_to_do() }}
{% endif %}
