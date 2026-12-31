-- 01_standby.sql: run on the primary while a healthy standby on slot wal_pressure_s1 replays 30
-- seconds late on purpose and pg_recvlogical consumes the logical slot wal_pressure_lg, under a light
-- write load. Neither is a finding: WAL in flight and a replay delay are not WAL piling up.
DO $$
DECLARE
    v_rows text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_stat_replication WHERE replay_lag > interval '1 second'
                    AND flush_lsn IS NOT NULL) THEN
        RAISE EXCEPTION 'the fixture is wrong: no standby replays late';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = 'wal_pressure_lg' AND active) THEN
        RAISE EXCEPTION 'the fixture is wrong: the logical slot is not active';
    END IF;
    SELECT string_agg(format('%s [%s]: %s', cause, object, evidence), '; ') INTO v_rows
      FROM wal_pressure()
     WHERE cause IN ('standby not consuming', 'slot holding WAL');
    IF v_rows IS NOT NULL THEN
        RAISE EXCEPTION 'healthy replication was reported: %', v_rows;
    END IF;
    IF wal_pressure_text() NOT LIKE 'no finding%' THEN
        RAISE EXCEPTION 'the text is not the healthy answer: %', wal_pressure_text();
    END IF;
    RAISE NOTICE 'healthy replication test passed: no finding';
END
$$;
