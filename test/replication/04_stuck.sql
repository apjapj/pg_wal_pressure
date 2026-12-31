-- 04_stuck.sql: run on the primary after the standby's WAL receiver and pg_recvlogical were frozen
-- (SIGSTOP) behind one small write. The gaps are small and never close; both must be reported, and
-- certain. ci/standby.sh retries this file until the consumers have been silent for 30 seconds.
DO $$
DECLARE
    s record;
    l record;
BEGIN
    SELECT * INTO s FROM wal_pressure() WHERE cause = 'standby not consuming' LIMIT 1;
    SELECT * INTO l FROM wal_pressure() WHERE cause = 'slot holding WAL' AND object = 'wal_pressure_lg';
    IF s.cause IS NULL THEN
        RAISE EXCEPTION 'the frozen standby is not reported';
    END IF;
    IF l.cause IS NULL THEN
        RAISE EXCEPTION 'the frozen logical consumer is not reported';
    END IF;
    IF s.certainty <> 'certain' OR l.certainty <> 'certain' THEN
        RAISE EXCEPTION 'the stuck findings are not certain: % %', s.certainty, l.certainty;
    END IF;
    IF s.evidence NOT LIKE '%replied%' AND s.evidence NOT LIKE '%flush lag%' THEN
        RAISE EXCEPTION 'the standby evidence gives no reason: %', s.evidence;
    END IF;
    IF l.retained_bytes >= pg_size_bytes(current_setting('max_wal_size')) THEN
        RAISE EXCEPTION 'the logical gap is not small: % bytes', l.retained_bytes;
    END IF;
    RAISE NOTICE 'stuck: % | %', s.evidence, l.evidence;
END
$$;
