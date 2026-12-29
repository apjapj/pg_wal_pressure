-- 07_alert_cleared.sql: run by ci/archive.sh right after 05_recovered_state.sql sampled the recovery.
\set ON_ERROR_STOP on
DO $$
BEGIN
    IF wal_pressure_notify_resolved() <> 1 THEN
        RAISE EXCEPTION 'the recovered archive did not send exactly one clear';
    END IF;
    IF EXISTS (SELECT 1 FROM wal_pressure_alert) THEN
        RAISE EXCEPTION 'an alert is still standing after the recovery';
    END IF;
END
$$;
