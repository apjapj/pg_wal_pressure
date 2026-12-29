-- 01_forced.sql: run by ci/checkpoints.sh after WAL volume forced checkpoints on a 32 MB max_wal_size.
\set ON_ERROR_STOP on
DO $$
DECLARE
    n bigint;
    r record;
BEGIN
    FOR r IN SELECT * FROM wal_pressure_checkpoints() LOOP
        RAISE NOTICE '% timed=% requested=% wal=% per_requested=% trigger=% verdict=%',
            r.basis, r.timed, r.requested, r.wal_bytes, r.wal_per_requested, r.trigger_bytes, r.verdict;
        IF r.verdict <> 'forced by load' OR r.certainty <> 'derived' THEN
            RAISE EXCEPTION 'basis %: verdict % (%), detail %', r.basis, r.verdict, r.certainty, r.detail;
        END IF;
        IF r.act NOT LIKE 'ALTER SYSTEM SET max_wal_size = ''64 MB''%' THEN
            RAISE EXCEPTION 'basis %: the Act is %', r.basis, r.act;
        END IF;
    END LOOP;
    -- Call first, then look: a query sees the table as it was when the query started.
    n := wal_pressure_notify();
    IF n <> 1 OR NOT EXISTS (SELECT 1 FROM wal_pressure_alert WHERE alert = 'checkpoints forced by load') THEN
        RAISE EXCEPTION 'forced checkpoints did not send exactly one onset';
    END IF;
END
$$;
