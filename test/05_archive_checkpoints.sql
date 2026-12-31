-- 05_archive_checkpoints.sql: the 0.2.0 archive state and forced-checkpoint readers.
--
-- The archive reader is checked here with archive_mode off, the scratch server's default; the
-- failing, waiting and recovered states run in ci/archive.sh, which owns a cluster with archiving
-- on. The checkpoint verdict rule is checked case by case through its pure helper, then once
-- against the live counters with CHECKPOINT commands, which are requested checkpoints that WAL
-- volume does not explain. The forced-by-load case runs in ci/checkpoints.sh, which owns a cluster
-- with a small max_wal_size.
--
-- No transaction: CHECKPOINT is refused inside one.
CREATE EXTENSION IF NOT EXISTS pgtap;

SELECT plan(24);

-- Archive state, archive_mode off: one row, said plainly.
SELECT is((SELECT count(*) FROM wal_pressure_archive()), 1::bigint,
    'the archive reader always returns one row');
SELECT is((SELECT archive_mode FROM wal_pressure_archive()),
    current_setting('archive_mode'),
    'the archive reader reports archive_mode');
SELECT CASE WHEN current_setting('archive_mode') = 'off'
            THEN ok((SELECT NOT failing_now FROM wal_pressure_archive()),
                    'with archive_mode off the archive is not failing')
            ELSE skip('archive_mode is on here; ci/archive.sh covers it', 1) END;
SELECT CASE WHEN current_setting('archive_mode') = 'off'
            THEN is((SELECT certainty FROM wal_pressure_archive()), 'certain',
                    'with archive_mode off the state is certain')
            ELSE skip('archive_mode is on here; ci/archive.sh covers it', 1) END;
SELECT CASE WHEN current_setting('archive_mode') = 'off'
            THEN ok((SELECT detail LIKE 'archive_mode is off%' FROM wal_pressure_archive()),
                    'with archive_mode off the detail says so')
            ELSE skip('archive_mode is on here; ci/archive.sh covers it', 1) END;

-- The verdict rule, one case each. Trigger = round(64 MB / 1.9) = 35,320,455 bytes.
SELECT is((SELECT verdict FROM wal_pressure_checkpoint_verdict(0, 0, 0, 67108864, 0.9, '1 hour', NULL)),
    'no checkpoint', 'no checkpoint counted');
SELECT is((SELECT verdict FROM wal_pressure_checkpoint_verdict(12, 0, 1000000000, 67108864, 0.9, '1 hour', NULL)),
    'timed', 'only timed checkpoints');
SELECT is((SELECT verdict FROM wal_pressure_checkpoint_verdict(12, 3, 1000000000, 67108864, 0.9, '1 hour', NULL)),
    'mostly timed', 'requested but outnumbered by timed');
SELECT is((SELECT verdict || '/' || certainty
             FROM wal_pressure_checkpoint_verdict(2, 10, 10 * 35320455::numeric, 67108864, 0.9, '1 hour', NULL)),
    'forced by load/derived', 'requested checkpoints that the WAL written explains are forced by load');
SELECT is((SELECT verdict FROM wal_pressure_checkpoint_verdict(2, 10, 5 * 35320455::numeric, 67108864, 0.9, '1 hour', NULL)),
    'forced by load', 'half the trigger per requested checkpoint is still forced by load');
SELECT is((SELECT verdict FROM wal_pressure_checkpoint_verdict(2, 10, 5 * 35320455::numeric - 1, 67108864, 0.9, '1 hour', NULL)),
    'requested, not by WAL volume', 'just under half the trigger is not WAL volume');
SELECT is((SELECT verdict || '/' || certainty
             FROM wal_pressure_checkpoint_verdict(2, 10, NULL, 67108864, 0.9, '1 hour', NULL)),
    'mostly requested/not established', 'without the WAL written the cause is not established');
SELECT is((SELECT verdict || '/' || certainty
             FROM wal_pressure_checkpoint_verdict(NULL, NULL, NULL, 67108864, 0.9, '1 hour', NULL)),
    'not established/not established', 'unreadable counters are not established');
SELECT is((SELECT trigger_bytes FROM wal_pressure_checkpoint_verdict(0, 0, 0, 67108864, 0.9, '1 hour', NULL)),
    35320455::numeric, 'the trigger is max_wal_size / (1 + checkpoint_completion_target)');
SELECT is((SELECT act FROM wal_pressure_checkpoint_verdict(2, 10, 10 * 35320455::numeric, 67108864, 0.9, '1 hour', NULL)),
    'ALTER SYSTEM SET max_wal_size = ''128 MB''; SELECT pg_reload_conf();',
    'forced by load prints a doubled max_wal_size and runs nothing');
SELECT is((SELECT act FROM wal_pressure_checkpoint_verdict(2, 10, 1, 67108864, 0.9, '1 hour', NULL)),
    NULL, 'checkpoints not forced by load print no statement');
SELECT is((SELECT checkpoint_interval FROM wal_pressure_checkpoint_verdict(2, 10, 1, 67108864, 0.9, '1 hour', NULL)),
    '00:05:00'::interval, 'the interval is the span divided by the checkpoints');

-- Live counters: reset the checkpoint and WAL counters together, then request checkpoints with
-- almost no WAL behind them.
DO $$
BEGIN
    BEGIN
        PERFORM pg_stat_reset_shared('checkpointer');
    EXCEPTION WHEN others THEN
        PERFORM pg_stat_reset_shared('bgwriter');
    END;
    PERFORM pg_stat_reset_shared('wal');
END
$$;
CHECKPOINT;
CHECKPOINT;
CHECKPOINT;
SELECT pg_stat_clear_snapshot();
-- Before PostgreSQL 15 the counters reach the view through the statistics collector, a moment late.
DO $$
BEGIN
    FOR i IN 1..100 LOOP
        EXIT WHEN (SELECT requested >= 3 FROM wal_pressure_checkpoint_counters());
        PERFORM pg_sleep(0.1);
        PERFORM pg_stat_clear_snapshot();
    END LOOP;
END
$$;

SELECT is((SELECT array_agg(basis ORDER BY basis) FROM wal_pressure_checkpoints()),
    ARRAY['sampled', 'since reset'], 'the checkpoint reader has a since-reset row and a sampled row');
SELECT ok((SELECT requested >= 3 FROM wal_pressure_checkpoints() WHERE basis = 'since reset'),
    'CHECKPOINT commands are counted as requested');
SELECT is((SELECT verdict FROM wal_pressure_checkpoints() WHERE basis = 'since reset'),
    'requested, not by WAL volume',
    'requested checkpoints with little WAL behind them are not called forced by load');
SELECT ok((SELECT wal_bytes IS NOT NULL FROM wal_pressure_checkpoints() WHERE basis = 'since reset'),
    'the WAL written is used when the two counters were reset together');

-- Every function pins search_path with pg_catalog first.
SELECT is(
    (SELECT count(*)
       FROM pg_proc p
       JOIN pg_depend d ON d.objid = p.oid AND d.classid = 'pg_proc'::regclass
                       AND d.refclassid = 'pg_extension'::regclass
       JOIN pg_extension e ON e.oid = d.refobjid
      WHERE e.extname = 'pg_wal_pressure'
        AND NOT ('search_path=pg_catalog, pg_temp' = ANY (coalesce(p.proconfig, '{}')))),
    0::bigint,
    'every extension function sets search_path = pg_catalog, pg_temp');

-- A role without pg_monitor sees no waiting count rather than zero (when archiving is on), and
-- the checkpoint reader works with plain EXECUTE.
DROP ROLE IF EXISTS wal_pressure_t05;
CREATE ROLE wal_pressure_t05;
GRANT EXECUTE ON FUNCTION wal_pressure_archive(), wal_pressure_checkpoints(interval),
    wal_pressure_checkpoint_counters(),
    wal_pressure_checkpoint_verdict(bigint, bigint, numeric, bigint, double precision, interval, text)
    TO wal_pressure_t05;
GRANT SELECT ON wal_pressure_snapshot TO wal_pressure_t05;
SET ROLE wal_pressure_t05;
SELECT is((SELECT ready_files FROM wal_pressure_archive()), NULL::integer,
    'without pg_ls_archive_statusdir() the waiting count is NULL, never zero');
SELECT is((SELECT count(*) FROM wal_pressure_checkpoints()), 2::bigint,
    'the checkpoint reader runs for a role with EXECUTE');
RESET ROLE;
REVOKE ALL ON wal_pressure_snapshot FROM wal_pressure_t05;
REVOKE ALL ON FUNCTION wal_pressure_archive(), wal_pressure_checkpoints(interval),
    wal_pressure_checkpoint_counters(),
    wal_pressure_checkpoint_verdict(bigint, bigint, numeric, bigint, double precision, interval, text)
    FROM wal_pressure_t05;
DROP ROLE wal_pressure_t05;

SELECT * FROM finish();
