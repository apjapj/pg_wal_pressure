-- 02_sample.sql: run on the primary while the delayed standby replays 30 seconds late. The sampler
-- records the walsender with its replay delay; the standby alert rung is flush lag, so a standby that
-- flushes promptly but replays late by design (recovery_min_apply_delay) does not alert.
\set ON_ERROR_STOP on
DO $$
DECLARE
    n bigint;
    s record;
    h record;
BEGIN
    SELECT * INTO s FROM wal_pressure_sample();
    IF s.senders < 1 THEN
        RAISE EXCEPTION 'the sample recorded no walsender';
    END IF;
    SELECT * INTO h FROM wal_pressure_history
     WHERE sampled_at = s.sampled_at AND kind = 'standby'
     ORDER BY replay_gap_bytes DESC NULLS LAST LIMIT 1;
    IF h.pid IS NULL OR h.pid = 0 OR h.sent_lsn IS NULL OR h.replay_lsn IS NULL THEN
        RAISE EXCEPTION 'the walsender row is incomplete: pid=% sent=% replay=%', h.pid, h.sent_lsn, h.replay_lsn;
    END IF;
    IF NOT (coalesce(h.replay_gap_bytes, 0) > 0 OR coalesce(h.replay_lag, '0') > '0') THEN
        RAISE EXCEPTION 'the delayed replay is not recorded: gap=% lag=%', h.replay_gap_bytes, h.replay_lag;
    END IF;
    n := wal_pressure_notify();
    IF EXISTS (SELECT 1 FROM wal_pressure_alert WHERE alert = 'standby not consuming') THEN
        RAISE EXCEPTION 'a standby that flushes promptly but replays late raised the standby alert';
    END IF;
    RAISE NOTICE 'sampled standby % flush_lag=% replay_lag=%', h.object, h.flush_lag, h.replay_lag;
END
$$;
