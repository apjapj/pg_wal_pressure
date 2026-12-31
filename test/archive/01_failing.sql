-- 01_failing.sql: run by ci/archive.sh while the last archive attempt has failed.
\set ON_ERROR_STOP on
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM wal_pressure() WHERE cause = 'archive failing') THEN
        RAISE EXCEPTION 'archive failing is not reported: %', wal_pressure_text();
    END IF;
END
$$;
