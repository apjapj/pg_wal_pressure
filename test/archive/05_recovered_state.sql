-- 05_recovered_state.sql: run by ci/archive.sh after the archive recovered and drained. The archive
-- reader still shows the last success and its age, with nothing waiting; the alert pair sends the
-- failure's clear once.
\set ON_ERROR_STOP on
DO $$
DECLARE
    a record;
BEGIN
    SELECT * INTO a FROM wal_pressure_archive();
    IF a.failing_now THEN
        RAISE EXCEPTION 'the recovered archive is still failing';
    END IF;
    IF a.ready_files <> 0 OR a.last_archived_time IS NULL OR a.last_archived_age IS NULL THEN
        RAISE EXCEPTION 'the recovered state is wrong: ready_files=% last_archived_time=%', a.ready_files, a.last_archived_time;
    END IF;
    IF a.detail NOT LIKE 'nothing is waiting%' THEN
        RAISE EXCEPTION 'the healthy archive detail is wrong: %', a.detail;
    END IF;
    PERFORM * FROM wal_pressure_sample();
    IF (SELECT archive_failing FROM wal_pressure_snapshot ORDER BY sampled_at DESC LIMIT 1) THEN
        RAISE EXCEPTION 'the sample still records a failing archive';
    END IF;
END
$$;
