-- 06_detect_review.sql: the 0.2.0 sampler, history, trend, prune and alerts.
--
-- The sampler runs live against a temporary replication slot. The alert rungs need a slot past
-- 1 GiB, a standby minutes behind and a failing archive at once, which a test server cannot hold, so
-- those cases write sample rows directly with fixed times and values; the alert functions read only
-- the latest sample, so they cannot tell the difference. The payloads are the real NOTIFYs, captured
-- by a listening dblink session. The extension tables are emptied before and after.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

SELECT plan(48);

DELETE FROM public.wal_pressure_alert;
DELETE FROM public.wal_pressure_snapshot;
DO $$
BEGIN
    BEGIN PERFORM dblink_disconnect('wp_listen'); EXCEPTION WHEN OTHERS THEN NULL; END;
END $$;

-- 1. A live sample.
SELECT pg_create_physical_replication_slot('wal_pressure_t06', true, true);
CREATE TEMP TABLE s1 AS SELECT * FROM public.wal_pressure_sample('2020-01-01 00:00+00');

SELECT ok((SELECT slots >= 1 FROM s1), 'the sample records the slots');
SELECT is((SELECT gaps FROM s1), '{}'::text[], 'a superuser sample records no gap');
SELECT is(
    (SELECT slot_type || '/' || (retained_bytes >= 0)::text FROM public.wal_pressure_history
      WHERE sampled_at = '2020-01-01 00:00+00' AND kind = 'slot' AND object = 'wal_pressure_t06'),
    'physical/true',
    'the slot is recorded with the WAL it retains');
SELECT ok(
    (SELECT wal_lsn IS NOT NULL AND checkpoints_timed IS NOT NULL AND archive_mode IS NOT NULL
            AND max_wal_size_bytes = pg_size_bytes(current_setting('max_wal_size'))
       FROM public.wal_pressure_snapshot WHERE sampled_at = '2020-01-01 00:00+00'),
    'the snapshot records the WAL position, checkpoint counters, archive mode and max_wal_size');
SELECT throws_ok(
    $$SELECT * FROM public.wal_pressure_sample('2020-01-01 00:00+00')$$,
    '23505', NULL, 'a second sample at the same instant is refused');
SELECT * FROM public.wal_pressure_sample('2020-01-01 00:01+00');
SELECT is(
    (SELECT samples FROM public.wal_pressure_trend() WHERE kind = 'slot' AND object = 'wal_pressure_t06'),
    2::bigint, 'the trend covers both samples of the slot');
SELECT pg_drop_replication_slot('wal_pressure_t06');

SELECT throws_ok($$SELECT * FROM public.wal_pressure_prune('-1 day')$$, '22023', NULL,
    'a negative prune interval is refused');
SELECT is((SELECT snapshots FROM public.wal_pressure_prune('0')), 2::bigint,
    'prune removes the samples older than the interval');
SELECT is((SELECT count(*) FROM public.wal_pressure_history), 0::bigint,
    'their history goes with them');

-- 2. Synthetic samples for the alert rules.
CREATE FUNCTION pg_temp.snap(p_at timestamptz, p_failing boolean DEFAULT false,
                             p_timed bigint DEFAULT 0, p_requested bigint DEFAULT 0,
                             p_lsn pg_lsn DEFAULT '0/0', p_reset timestamptz DEFAULT '2029-01-01 00:00+00',
                             p_gaps text[] DEFAULT '{}')
RETURNS void LANGUAGE sql AS $$
    INSERT INTO public.wal_pressure_snapshot (sampled_at, wal_lsn, checkpoints_timed,
        checkpoints_requested, checkpointer_reset, max_wal_size_bytes, checkpoint_completion_target,
        archive_mode, failed_count, last_failed_time, last_archived_time, archive_failing,
        ready_files, gaps)
    VALUES (p_at, p_lsn, p_timed, p_requested, p_reset, 67108864, 0.9, 'on',
            CASE WHEN p_failing THEN 3 ELSE 0 END,
            CASE WHEN p_failing THEN p_at END, NULL, p_failing,
            CASE WHEN p_failing THEN 7 ELSE 0 END, p_gaps);
$$;
CREATE FUNCTION pg_temp.slot(p_at timestamptz, p_name text, p_bytes numeric)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO public.wal_pressure_history (sampled_at, kind, object, pid, slot_type, active, wal_status, retained_bytes)
    VALUES (p_at, 'slot', p_name, 0, 'physical', false, 'extended', p_bytes);
$$;
CREATE FUNCTION pg_temp.standby(p_at timestamptz, p_name text, p_pid integer, p_lag interval, p_gap numeric)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO public.wal_pressure_history (sampled_at, kind, object, pid, state, flush_gap_bytes, flush_lag)
    VALUES (p_at, 'standby', p_name, p_pid, 'streaming', p_gap, p_lag);
$$;

SELECT dblink_connect('wp_listen', 'dbname=' || current_database());
SELECT dblink_exec('wp_listen', 'LISTEN wal_pressure');
CREATE TEMP TABLE wp_payloads (notify_name text, be_pid integer, extra text);
CREATE FUNCTION pg_temp.collect(p_event text, p_subject text, p_level integer) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    v jsonb;
BEGIN
    FOR i IN 1..100 LOOP
        INSERT INTO wp_payloads SELECT * FROM dblink_get_notify('wp_listen');
        SELECT extra::jsonb INTO v FROM wp_payloads
         WHERE extra::jsonb ->> 'event' = p_event AND extra::jsonb ->> 'subject' = p_subject
           AND (extra::jsonb ->> 'level')::integer = p_level
         LIMIT 1;
        EXIT WHEN v IS NOT NULL;
        PERFORM pg_sleep(0.05);
    END LOOP;
    RETURN v;
END $$;

-- S1: below every rung.
SELECT pg_temp.snap('2031-01-01 00:00+00');
SELECT pg_temp.slot('2031-01-01 00:00+00', 'a', 536870912);
SELECT pg_temp.standby('2031-01-01 00:00+00', 'x', 101, '10 seconds', 1000);
SELECT is(public.wal_pressure_notify(), 0::bigint, 'nothing past a rung sends nothing');

-- S2: slot at 1.5 GiB, standby 40 s behind (two walsenders, the worse counts), archive failing.
SELECT pg_temp.snap('2031-01-01 00:01+00', true);
SELECT pg_temp.slot('2031-01-01 00:01+00', 'a', 1610612736);
SELECT pg_temp.standby('2031-01-01 00:01+00', 'x', 101, '40 seconds', 5000);
SELECT pg_temp.standby('2031-01-01 00:01+00', 'x', 102, '5 seconds', 100);
SELECT is(public.wal_pressure_notify(), 3::bigint, 'slot, standby and archive each send one onset');
SELECT is(public.wal_pressure_notify(), 0::bigint, 'the same sample sends nothing twice');

CREATE TEMP TABLE p_slot AS SELECT pg_temp.collect('alerting', 'wal slot holding WAL a', 1) AS p;
CREATE TEMP TABLE p_stby AS SELECT pg_temp.collect('alerting', 'wal standby not consuming x', 1) AS p;
CREATE TEMP TABLE p_arch AS SELECT pg_temp.collect('alerting', 'wal archive failing', 1) AS p;

SELECT ok((SELECT p ?& ARRAY['tool', 'channel', 'event', 'subject', 'sampled_at'] FROM p_slot),
    'the slot onset has the five family keys');
SELECT is((SELECT p ->> 'tool' || '/' || (p ->> 'channel') FROM p_slot), 'pg_wal_pressure/wal_pressure',
    'tool and channel name the extension and its channel');
SELECT ok((SELECT p ? 'previous_level' AND p -> 'previous_level' = 'null'::jsonb FROM p_slot),
    'an onset carries previous_level as null');
SELECT is((SELECT (p ->> 'retained_bytes')::numeric FROM p_slot), 1610612736::numeric,
    'the slot onset carries the retained bytes');
SELECT is((SELECT (p ->> 'flush_lag_seconds')::numeric FROM p_stby), 40::numeric,
    'the standby onset carries the worst flush lag under that name');
SELECT is((SELECT (p ->> 'ready_files')::integer FROM p_arch), 7,
    'the archive onset carries the files waiting');
SELECT is((SELECT p ->> 'sample_time' FROM p_arch)::timestamptz, '2031-01-01 00:01+00'::timestamptz,
    'sample_time names the sample the alert was read from');
SELECT ok((SELECT length(p::text) < 7999 FROM p_slot), 'the payload is under the NOTIFY ceiling');

-- S3: higher, but not yet double the notified value.
SELECT pg_temp.snap('2031-01-01 00:02+00', true);
SELECT pg_temp.slot('2031-01-01 00:02+00', 'a', 2684354560);
SELECT pg_temp.standby('2031-01-01 00:02+00', 'x', 101, '70 seconds', 9000);
SELECT is(public.wal_pressure_notify(), 0::bigint, 'growth short of double sends nothing');
SELECT is((SELECT peak_value FROM public.wal_pressure_alert WHERE alert = 'slot holding WAL'),
    2684354560::numeric, 'the peak is kept between notifications');

-- S4: double the value at the last notification: one escalation each.
SELECT pg_temp.snap('2031-01-01 00:03+00', true);
SELECT pg_temp.slot('2031-01-01 00:03+00', 'a', 3221225472);
SELECT pg_temp.standby('2031-01-01 00:03+00', 'x', 101, '80 seconds', 12000);
SELECT is(public.wal_pressure_notify(), 2::bigint, 'the slot and the standby escalate once each');
CREATE TEMP TABLE p_esc AS SELECT pg_temp.collect('alerting', 'wal slot holding WAL a', 2) AS p;
SELECT is((SELECT (p ->> 'previous_level')::integer FROM p_esc), 1,
    'an escalation names the level it replaced');
SELECT is((SELECT p ->> 'event' FROM p_esc), 'alerting', 'an escalation is an alerting event');
SELECT is((SELECT notified_value FROM public.wal_pressure_alert WHERE alert = 'standby not consuming'),
    80::numeric, 'the next standby rung is measured from 80 seconds');
SELECT is(public.wal_pressure_notify_resolved(), 0::bigint, 'nothing clears while every problem stands');

-- S5: the archive recovered; the slot is under 1 GiB but over 512 MiB; the standby lag time is gone
-- but WAL is still unflushed.
SELECT pg_temp.snap('2031-01-01 00:04+00', false);
SELECT pg_temp.slot('2031-01-01 00:04+00', 'a', 966367641);
SELECT pg_temp.standby('2031-01-01 00:04+00', 'x', 101, NULL, 100);
SELECT is(public.wal_pressure_notify_resolved(), 1::bigint, 'only the archive clears');
CREATE TEMP TABLE c_arch AS SELECT pg_temp.collect('cleared', 'wal archive failing', 1) AS p;
SELECT is((SELECT p ->> 'reason' FROM c_arch), 'a file was archived after the last failure',
    'the archive clear says why');
SELECT ok((SELECT NOT (p ? 'previous_level') FROM c_arch), 'a clear has no previous_level');
SELECT is(public.wal_pressure_notify(), 0::bigint, 'a slot under 1 GiB with a standing alert sends nothing');

-- S5b: the standby's lag time cannot be read (the sample lacked pg_read_all_stats): no clear.
SELECT pg_temp.snap('2031-01-01 00:04:30+00', false, p_gaps => ARRAY['standby: test gap']);
SELECT pg_temp.slot('2031-01-01 00:04:30+00', 'a', 966367641);
SELECT pg_temp.standby('2031-01-01 00:04:30+00', 'x', 101, NULL, NULL);
SELECT is(public.wal_pressure_notify_resolved(), 0::bigint, 'an unreadable lag does not clear the standby');

-- S6: the slot is under 512 MiB and the standby is gone.
SELECT pg_temp.snap('2031-01-01 00:05+00', false);
SELECT pg_temp.slot('2031-01-01 00:05+00', 'a', 104857600);
SELECT is(public.wal_pressure_notify_resolved(), 2::bigint, 'the slot and the standby clear');
CREATE TEMP TABLE c_slot AS SELECT pg_temp.collect('cleared', 'wal slot holding WAL a', 2) AS p;
CREATE TEMP TABLE c_stby AS SELECT pg_temp.collect('cleared', 'wal standby not consuming x', 2) AS p;
SELECT is((SELECT p ->> 'reason' FROM c_slot), 'the slot retains less than 512 MiB',
    'the slot clear says why');
SELECT is((SELECT (p ->> 'peak_value')::numeric FROM c_slot), 3221225472::numeric,
    'the slot clear carries the peak, at the last level reached');
SELECT ok((SELECT p ->> 'reason' LIKE 'no walsender%' FROM c_stby), 'the standby clear says why');
SELECT is((SELECT count(*) FROM public.wal_pressure_alert), 0::bigint, 'no alert is left standing');
SELECT is(public.wal_pressure_notify_resolved(), 0::bigint, 'a clear is sent once');

-- 3. Checkpoints forced by load, from two samples: 10 requested checkpoints and 1 GiB of WAL
-- against a 64 MB max_wal_size (trigger 33.7 MiB).
DELETE FROM public.wal_pressure_snapshot;
SELECT pg_temp.snap('2031-01-02 00:00+00', p_timed => 5, p_requested => 2, p_lsn => '0/0');
SELECT pg_temp.snap('2031-01-02 00:10+00', p_timed => 5, p_requested => 12, p_lsn => '0/40000000');
SELECT is((SELECT verdict FROM public.wal_pressure_checkpoints() WHERE basis = 'sampled'),
    'forced by load', 'the sampled basis finds checkpoints forced by load');
SELECT is((SELECT requested || '/' || timed || '/' || wal_bytes FROM public.wal_pressure_checkpoints()
            WHERE basis = 'sampled'),
    '10/0/1073741824', 'the sampled basis uses counter deltas and the WAL between the positions');
SELECT is(public.wal_pressure_notify(), 1::bigint, 'forced checkpoints send one onset');
CREATE TEMP TABLE p_cp AS SELECT pg_temp.collect('alerting', 'wal checkpoints forced by load', 1) AS p;
SELECT is((SELECT (p ->> 'checkpoints_requested')::bigint FROM p_cp), 10::bigint,
    'the checkpoint onset carries the requested count');

-- A counter reset between samples leaves the window not established, and that does not clear.
SELECT pg_temp.snap('2031-01-02 00:11+00', p_timed => 0, p_requested => 0, p_lsn => '0/40000000',
                    p_reset => '2031-01-02 00:10:30+00');
SELECT is((SELECT verdict FROM public.wal_pressure_checkpoints() WHERE basis = 'sampled'),
    'not established', 'a counter reset inside the window is not established');
SELECT is(public.wal_pressure_notify_resolved(), 0::bigint, 'a not-established window does not clear');
-- A quiet window with the same reset clears.
SELECT pg_temp.snap('2031-01-02 00:12+00', p_timed => 1, p_requested => 0, p_lsn => '0/40001000',
                    p_reset => '2031-01-02 00:10:30+00');
SELECT is(public.wal_pressure_notify_resolved(), 1::bigint, 'a window of timed checkpoints clears it');

SELECT dblink_disconnect('wp_listen');
DELETE FROM public.wal_pressure_alert;
DELETE FROM public.wal_pressure_snapshot;

-- 4. A scheduling role with exactly the grants INSTALL.md lists, and no pg_read_all_stats.
DROP ROLE IF EXISTS wal_pressure_t06;
CREATE ROLE wal_pressure_t06;
GRANT EXECUTE ON FUNCTION public.wal_pressure_sample(timestamptz), public.wal_pressure_prune(interval),
    public.wal_pressure_archive(), public.wal_pressure_checkpoint_counters(),
    public.wal_pressure_checkpoints(interval),
    public.wal_pressure_checkpoint_verdict(bigint, bigint, numeric, bigint, double precision, interval, text),
    public.wal_pressure_notify(interval), public.wal_pressure_notify_resolved(interval)
    TO wal_pressure_t06;
GRANT SELECT, INSERT, DELETE ON public.wal_pressure_snapshot, public.wal_pressure_history TO wal_pressure_t06;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.wal_pressure_alert TO wal_pressure_t06;
SET ROLE wal_pressure_t06;
SELECT lives_ok($$SELECT * FROM public.wal_pressure_sample()$$,
    'the sampler runs with the documented grants');
SELECT ok((SELECT bool_or(g LIKE 'standby: pg_read_all_stats is missing%')
             FROM public.wal_pressure_snapshot, unnest(gaps) g),
    'without pg_read_all_stats the sample records the standby gap');
SELECT lives_ok($$SELECT public.wal_pressure_notify(), public.wal_pressure_notify_resolved(),
                         public.wal_pressure_prune('0')$$,
    'the alert pair and the prune run with the documented grants');
RESET ROLE;
REVOKE ALL ON public.wal_pressure_snapshot, public.wal_pressure_history, public.wal_pressure_alert
    FROM wal_pressure_t06;
REVOKE ALL ON FUNCTION public.wal_pressure_sample(timestamptz), public.wal_pressure_prune(interval),
    public.wal_pressure_archive(), public.wal_pressure_checkpoint_counters(),
    public.wal_pressure_checkpoints(interval),
    public.wal_pressure_checkpoint_verdict(bigint, bigint, numeric, bigint, double precision, interval, text),
    public.wal_pressure_notify(interval), public.wal_pressure_notify_resolved(interval)
    FROM wal_pressure_t06;
DROP ROLE wal_pressure_t06;
DELETE FROM public.wal_pressure_alert;
DELETE FROM public.wal_pressure_snapshot;

SELECT * FROM finish();
