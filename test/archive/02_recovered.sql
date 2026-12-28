-- 02_recovered.sql: run by ci/archive.sh after the failed segment has been archived.
\set ON_ERROR_STOP on
DO $$
BEGIN
    IF (SELECT failed_count FROM pg_stat_archiver) = 0 THEN
        RAISE EXCEPTION 'the fixture lost the earlier failure count';
    END IF;
    IF EXISTS (SELECT 1 FROM wal_pressure() WHERE cause = 'archive failing') THEN
        RAISE EXCEPTION 'archive failing is still reported: %', wal_pressure_text();
    END IF;
END
$$;
