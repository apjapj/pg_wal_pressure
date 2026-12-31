-- vendored from the extension template at aef055d86ed9; do not edit here.
-- Edit the template and re-run its sync.sh for this repository.
-- template-sha256: 26c6c832baeb6f547f778a2da5119480d73d45006aeba0dc21f5b8c71da6a0a7
-- 00_install.sql: the extension installs, reports a version, and keeps its objects out of PUBLIC's
-- hands. Extension-level invariants only; the stage-specific object list belongs in 01_*.sql.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(7);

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

-- A function body that is looked up at run time must not let the caller's search_path, or a
-- schema other roles can create objects in, choose its functions, operators, types or relations:
-- it pins search_path to pg_catalog, pg_temp and qualifies every extension object. Two documented
-- exceptions (docs/extension-template.md):
--   * a SQL-standard body (BEGIN ATOMIC or RETURN) resolved its names when it was created; the next
--     assertion checks that it bound only catalog and extension objects;
--   * a procedure that commits cannot carry a SET clause; it pins the path itself with
--     PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true) as its first
--     statement and after every COMMIT or ROLLBACK. Here it is exempt when its body holds a COMMIT
--     or ROLLBACK and at least one more pin than those; the release kit's static check enforces the
--     placement and that nothing before the first pin names anything without a schema.
-- C and internal functions are not checked.
SELECT is(
    (SELECT string_agg(p.oid::regprocedure::text, ', ' ORDER BY p.oid::regprocedure::text)
       FROM pg_proc p
       JOIN pg_language l ON l.oid = p.prolang
       JOIN pg_depend d ON d.objid = p.oid
                       AND d.classid = 'pg_proc'::regclass
                       AND d.refclassid = 'pg_extension'::regclass
                       AND d.deptype = 'e'
       JOIN pg_extension e ON e.oid = d.refobjid
      WHERE e.extname = 'pg_wal_pressure'
        AND p.prokind IN ('f', 'p', 'w')
        AND l.lanname NOT IN ('c', 'internal')
        AND p.prosqlbody IS NULL
        AND NOT (p.prokind = 'p'
                 AND p.proconfig IS NULL
                 AND p.prosrc ~* '\m(commit|rollback)\M'
                 AND (SELECT count(*) FROM regexp_matches(p.prosrc,
                        $re$pg_catalog\.set_config\(\s*'search_path'\s*,\s*'pg_catalog,\s*pg_temp'\s*,\s*true\s*\)$re$, 'gi'))
                     > (SELECT count(*) FROM regexp_matches(p.prosrc, '\m(commit|rollback)\M', 'gi')))
        AND NOT EXISTS (
            SELECT 1 FROM unnest(p.proconfig) c
             WHERE c ~ '^search_path="?pg_catalog"?, ?"?pg_temp"?$'
        )),
    NULL,
    'every extension function pins search_path to pg_catalog, pg_temp or has a SQL-standard body'
);

-- A SQL-standard body was bound under the install-time path. In a schema others could write to
-- before the install, an unqualified call could have bound to a planted, better-matching overload
-- for good, so such a body may depend only on catalog objects and the extension's own.
SELECT is(
    (SELECT string_agg(DISTINCT p.oid::regprocedure::text || ' uses '
                       || pg_describe_object(dep.refclassid, dep.refobjid, dep.refobjsubid), ', ')
       FROM pg_proc p
       JOIN pg_depend d ON d.objid = p.oid
                       AND d.classid = 'pg_proc'::regclass
                       AND d.refclassid = 'pg_extension'::regclass
                       AND d.deptype = 'e'
       JOIN pg_extension e ON e.oid = d.refobjid
       JOIN pg_depend dep ON dep.classid = 'pg_proc'::regclass
                         AND dep.objid = p.oid
                         AND dep.deptype = 'n'
                         AND dep.refclassid IN ('pg_proc'::regclass, 'pg_operator'::regclass,
                                                'pg_type'::regclass, 'pg_class'::regclass)
      WHERE e.extname = 'pg_wal_pressure'
        AND p.prosqlbody IS NOT NULL
        AND (pg_identify_object(dep.refclassid, dep.refobjid, 0)).schema <> 'pg_catalog'
        AND NOT EXISTS (
            SELECT 1 FROM pg_depend m
             WHERE m.classid = dep.refclassid AND m.objid = dep.refobjid
               AND m.refclassid = 'pg_extension'::regclass AND m.refobjid = e.oid
               AND m.deptype = 'e')),
    NULL,
    'every SQL-standard body uses only catalog objects and the extension''s own'
);

SELECT * FROM finish();
ROLLBACK;
