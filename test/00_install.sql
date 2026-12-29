-- vendored from the extension template at f8692d148fee; do not edit here.
-- Edit the template and re-run its sync.sh for this repository.
-- template-sha256: f08a4054acab36f5df84a926d6196cf60509b4d996d8a7e6a5eb5de04a8e3274
-- 00_install.sql: the extension installs, reports a version, and keeps its objects out of PUBLIC's
-- hands. Extension-level invariants only; the stage-specific object list belongs in 01_*.sql.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(5);

SELECT has_extension('pg_wal_pressure');

SELECT matches(
    (SELECT extversion FROM pg_extension WHERE extname = 'pg_wal_pressure'),
    '^[0-9]+\.[0-9]+\.[0-9]+$',
    'the extension reports a version'
);

SELECT ok(
    NOT EXISTS (
        SELECT 1
          FROM pg_proc p
          JOIN pg_depend d ON d.objid = p.oid
                          AND d.classid = 'pg_proc'::regclass
                          AND d.refclassid = 'pg_extension'::regclass
          JOIN pg_extension e ON e.oid = d.refobjid
          CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) AS acl
         WHERE e.extname = 'pg_wal_pressure'
           AND acl.grantee = 0
           AND acl.privilege_type = 'EXECUTE'
    ),
    'no extension function is executable by PUBLIC'
);

SELECT ok(
    NOT EXISTS (
        SELECT 1
          FROM pg_class c
          JOIN pg_depend d ON d.objid = c.oid
                          AND d.classid = 'pg_class'::regclass
                          AND d.refclassid = 'pg_extension'::regclass
          JOIN pg_extension e ON e.oid = d.refobjid
          CROSS JOIN LATERAL aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) AS acl
         WHERE e.extname = 'pg_wal_pressure'
           AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
           AND acl.grantee = 0
           AND acl.privilege_type IN ('SELECT', 'INSERT', 'UPDATE', 'DELETE')
    ),
    'no extension table is readable or writable by PUBLIC'
);

SELECT ok(
    NOT EXISTS (
        SELECT 1
          FROM pg_proc p
          JOIN pg_depend d ON d.objid = p.oid
                          AND d.classid = 'pg_proc'::regclass
                          AND d.refclassid = 'pg_extension'::regclass
          JOIN pg_extension e ON e.oid = d.refobjid
         WHERE e.extname = 'pg_wal_pressure'
           AND p.prosecdef
    ),
    'no extension function is SECURITY DEFINER'
);

SELECT * FROM finish();
ROLLBACK;
