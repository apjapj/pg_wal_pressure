-- 03_closeout.sql: close-out audit regressions for search_path and the WAL-generation row.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

CREATE SCHEMA pwp_audit_evil;
CREATE TABLE pwp_audit_canary (n integer);
CREATE FUNCTION pwp_audit_evil.pg_is_in_recovery() RETURNS boolean
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO pwp_audit_canary VALUES (1);
  RETURN false;
END
$$;

SELECT plan(5);

SELECT is(
    (SELECT count(*)
       FROM pg_proc p
       JOIN pg_depend d ON d.objid = p.oid
                       AND d.classid = 'pg_proc'::regclass
                       AND d.refclassid = 'pg_extension'::regclass
       JOIN pg_extension e ON e.oid = d.refobjid
      WHERE e.extname = 'pg_wal_pressure'
        AND NOT EXISTS (
          SELECT 1 FROM unnest(coalesce(p.proconfig, ARRAY[]::text[])) c
           WHERE c LIKE 'search_path=%'
        )),
    0::bigint,
    'every extension function pins search_path'
);

SET LOCAL search_path = pwp_audit_evil, pg_catalog, public;
SELECT lives_ok(
    'SELECT * FROM public.wal_pressure()',
    'the reader runs while an evil schema is first'
);
RESET search_path;
SELECT is(
    (SELECT count(*) FROM pwp_audit_canary),
    0::bigint,
    'the evil pg_is_in_recovery canary did not run'
);
SELECT is(
    (SELECT count(*) FROM wal_pressure()
      WHERE cause = 'WAL generation is high, no retention'),
    0::bigint,
    'a cumulative one-shot call does not return the unmeasured generation cause'
);
SELECT is(
    wal_pressure_text(),
    'no finding: no current WAL retention, standby gap or archive failure found',
    'the healthy answer is reachable on a server with no current finding'
);

SELECT * FROM finish();
ROLLBACK;
