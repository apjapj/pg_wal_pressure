-- 04_failing_state.sql: run by ci/archive.sh while the last archive attempt has failed and a segment
-- waits. The 0.2.0 archive reader and sampler must show the failure and the waiting files; a role
-- without pg_monitor must get NULL for the waiting count, never zero.
\set ON_ERROR_STOP on
DO $$
DECLARE
    a record;
    s record;
BEGIN
    SELECT * INTO a FROM wal_pressure_archive();
    IF NOT a.failing_now THEN
        RAISE EXCEPTION 'the archive reader does not show the current failure';
    END IF;
    IF a.ready_files IS NULL OR a.ready_files < 1 OR a.oldest_ready IS NULL OR a.oldest_ready_age IS NULL THEN
        RAISE EXCEPTION 'the waiting files are not counted: ready_files=% oldest_ready=%', a.ready_files, a.oldest_ready;
    END IF;
    IF a.certainty <> 'certain' OR a.detail NOT LIKE 'the last attempt failed%' THEN
        RAISE EXCEPTION 'the failing detail is wrong: % / %', a.certainty, a.detail;
    END IF;
    SELECT * INTO s FROM wal_pressure_sample();
    IF NOT (SELECT archive_failing AND ready_files >= 1 FROM wal_pressure_snapshot WHERE sampled_at = s.sampled_at) THEN
        RAISE EXCEPTION 'the sample did not record the failing archive and its waiting files';
    END IF;
END
$$;
DROP ROLE IF EXISTS wal_pressure_arch_ro;
CREATE ROLE wal_pressure_arch_ro;
GRANT EXECUTE ON FUNCTION wal_pressure_archive() TO wal_pressure_arch_ro;
SET ROLE wal_pressure_arch_ro;
DO $$
DECLARE
    a record;
BEGIN
    SELECT * INTO a FROM wal_pressure_archive();
    IF a.ready_files IS NOT NULL OR a.certainty <> 'not established' THEN
        RAISE EXCEPTION 'without pg_monitor the waiting count is % (%), not NULL and not established', a.ready_files, a.certainty;
    END IF;
    IF NOT a.failing_now THEN
        RAISE EXCEPTION 'without pg_monitor the failure itself must still show';
    END IF;
END
$$;
RESET ROLE;
REVOKE ALL ON FUNCTION wal_pressure_archive() FROM wal_pressure_arch_ro;
DROP ROLE wal_pressure_arch_ro;
