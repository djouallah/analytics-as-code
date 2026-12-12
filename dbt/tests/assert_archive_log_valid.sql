-- Test: Files/csv_archive_log.parquet schema and domain invariants (replaces the schema tests
-- formerly on landing.stg_csv_archive_log).
SELECT
  source_type,
  source_filename,
  csv_filename,
  archived_at
FROM {{ archive_log() }}
WHERE source_filename IS NULL
   OR source_type IS NULL
   OR csv_filename IS NULL
   OR archived_at IS NULL
   OR source_type NOT IN (
     'daily', 'scada_today', 'price_today', 'interconnector_monthly',
     'rooftop_today', 'rooftop_weekly', 'rooftop_monthly',
     'duid_data', 'duid_facilities', 'duid_wa_energy', 'duid_geo_data',
     'duid_registration', 'duid_unregistered',
     'duid_genunits', 'duid_dualloc', 'duid_interconnector'
   )
