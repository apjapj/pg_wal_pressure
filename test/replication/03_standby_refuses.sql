-- 03_standby_refuses.sql: run on the standby. The readers answer there, but the sampler and the alert
-- pair refuse with a clear error instead of failing on a read-only write.
\set ON_ERROR_STOP on
DO $$
BEGIN
    BEGIN
        PERFORM * FROM wal_pressure_sample();
        RAISE EXCEPTION 'the sampler ran on a standby';
    EXCEPTION WHEN read_only_sql_transaction THEN
        IF SQLERRM NOT LIKE 'wal_pressure_sample: this server is a standby%' THEN
            RAISE;
        END IF;
    END;
    BEGIN
        PERFORM wal_pressure_notify();
        RAISE EXCEPTION 'the alert function ran on a standby';
    EXCEPTION WHEN read_only_sql_transaction THEN
        NULL;
    END;
    IF (SELECT count(*) FROM wal_pressure_archive()) <> 1 THEN
        RAISE EXCEPTION 'the archive reader does not answer on a standby';
    END IF;
END
$$;
