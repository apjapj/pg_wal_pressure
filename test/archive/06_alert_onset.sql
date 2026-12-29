-- 06_alert_onset.sql: run by ci/archive.sh right after 04_failing_state.sql sampled the failure.
\set ON_ERROR_STOP on
DO $$
BEGIN
    IF wal_pressure_notify() <> 1 THEN
        RAISE EXCEPTION 'the live failing archive did not send exactly one onset';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM wal_pressure_alert WHERE alert = 'archive failing' AND level = 1) THEN
        RAISE EXCEPTION 'the archive alert is not standing';
    END IF;
    IF wal_pressure_notify() <> 0 THEN
        RAISE EXCEPTION 'the same sample sent the archive onset twice';
    END IF;
END
$$;
