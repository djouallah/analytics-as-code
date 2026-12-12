-- Files/csv_archive_log.parquet should have each (source_type, source_filename, csv_filename)
-- once. Warn-only: duplicates are tolerated downstream (the fact pre-hooks SELECT DISTINCT).
{{ config(severity='warn') }}
SELECT source_type, source_filename, csv_filename, COUNT(*) AS n
FROM {{ archive_log() }}
GROUP BY ALL
HAVING COUNT(*) > 1
