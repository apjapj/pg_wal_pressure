-- 04_current_state.sql: the current-state rules for cumulative readings.
-- A one-shot call must not turn cumulative checkpoint counters into "checkpoint pressure", and must
-- not return an unmeasured "WAL generation is high" row. On a server with no current finding the
-- reader returns no rows and the text reader returns the healthy answer.
--
-- This file deliberately has no transaction: CHECKPOINT is forbidden inside one. The shared
-- checkpointer counters are reset first where the server supports it, so the fixture is
-- deterministic on a new server and on a long-running one.
CREATE EXTENSION IF NOT EXISTS pgtap;

SELECT plan(4);

DO $$
BEGIN
    BEGIN
        PERFORM pg_stat_reset_shared('checkpointer');
    EXCEPTION WHEN others THEN
        PERFORM pg_stat_reset_shared('bgwriter');
    END;
END
$$;

CHECKPOINT;

SELECT is(
    (SELECT count(*) FROM wal_pressure()
      WHERE cause = 'checkpoint pressure'),
    0::bigint,
    'one cumulative checkpoint reading does not claim checkpoint pressure'
);

SELECT is(
    (SELECT count(*) FROM wal_pressure()
      WHERE cause = 'WAL generation is high, no retention'),
    0::bigint,
    'one cumulative WAL reading does not claim high WAL generation'
);

SELECT is(
    (SELECT count(*) FROM wal_pressure()),
    0::bigint,
    'a server with no current finding returns no rows'
);

SELECT is(
    wal_pressure_text(),
    'no finding: no current WAL retention, standby gap or archive failure found',
    'the healthy answer is reachable and does not claim an unmeasured rate'
);

SELECT * FROM finish();
