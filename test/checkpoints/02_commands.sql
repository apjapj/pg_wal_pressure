-- 02_commands.sql: run by ci/checkpoints.sh after a counter reset and four CHECKPOINT commands.
\set ON_ERROR_STOP on
DO $$
DECLARE
    n bigint;
    r record;
BEGIN
    FOR r IN SELECT * FROM wal_pressure_checkpoints() LOOP
        RAISE NOTICE '% timed=% requested=% wal=% verdict=%',
            r.basis, r.timed, r.requested, r.wal_bytes, r.verdict;
        IF r.verdict <> 'requested, not by WAL volume' THEN
            RAISE EXCEPTION 'basis %: verdict % (%), detail %', r.basis, r.verdict, r.certainty, r.detail;
        END IF;
        IF r.act IS NOT NULL THEN
            RAISE EXCEPTION 'basis %: an Act was printed for CHECKPOINT commands', r.basis;
        END IF;
    END LOOP;
    n := wal_pressure_notify_resolved();
    IF n <> 1 OR EXISTS (SELECT 1 FROM wal_pressure_alert) THEN
        RAISE EXCEPTION 'the checkpoint alert did not clear once';
    END IF;
END
$$;
