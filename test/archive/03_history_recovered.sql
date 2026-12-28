-- 03_history_recovered.sql: run by ci/archive.sh while the last success is a timeline history file
-- whose time is later than the last failure. The archiver's own ordering says the failure is no
-- longer current, so no archive-failing row may be invented from the history file name.
\set ON_ERROR_STOP on
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
          FROM pg_stat_archiver
         WHERE failed_count > 0
           AND last_archived_time > last_failed_time
           AND last_archived_wal LIKE '%.history'
    ) THEN
        RAISE EXCEPTION 'the fixture is not at the history-success recovery point';
    END IF;
    IF EXISTS (SELECT 1 FROM wal_pressure() WHERE cause = 'archive failing') THEN
        RAISE EXCEPTION 'archive failing is still reported after the newer history success: %',
            wal_pressure_text();
    END IF;
END
$$;
