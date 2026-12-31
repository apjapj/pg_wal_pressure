-- vendored from the extension template at aef055d86ed9; do not edit here.
-- Edit the template and re-run its sync.sh for this repository.
-- template-sha256: 74351abd27e913fe232eccdb5fc88c70a4938f28ff599d702520da8976cc0a64
-- ci/plant-binding.sql: plant operators and functions that a stored expression could bind to.
-- Run by ci/check-planted-binding.sh in a scratch database, before CREATE EXTENSION or ALTER
-- EXTENSION UPDATE. psql variables: schema (where the extension installs), names (a comma list of
-- the function names the extension's scripts call).
--
-- A view, a column default, a CHECK constraint, a generated column, an index expression and a
-- SQL-standard body are stored as parse trees: their operators and functions are bound once, when
-- they are created, under the installer's search_path. Two kinds of plant can win that lookup:
--   exact:  the same name and argument types as a catalog object, in another schema. The catalog
--           wins unless a script lists a schema ahead of pg_catalog in its own search_path.
--   better: a name and argument types the catalog has no exact match for, where the call still
--           resolves through an implicit cast (numeric / integer, varchar ~~ varchar ...). The
--           plant is an exact match and wins.
-- Each plant does nothing harmful; ci/check-planted-binding.sh fails if anything depends on one.
\set ON_ERROR_STOP 1
SET client_min_messages = warning;
CREATE TABLE IF NOT EXISTS pg_temp.planted (kind text, oid oid);
-- What is already in the schema (an old version of the extension before an update) is not a plant.
CREATE TABLE pg_temp.before_plant AS
    SELECT 'pg_catalog.pg_proc'::pg_catalog.regclass AS cls, oid FROM pg_catalog.pg_proc
    UNION ALL SELECT 'pg_catalog.pg_operator'::pg_catalog.regclass, oid FROM pg_catalog.pg_operator;
-- psql does not expand variables inside a dollar-quoted body, so they travel as settings.
SELECT pg_catalog.set_config('plant.schema', :'schema', false), pg_catalog.set_config('plant.names', :'names', false) \gset
DO $plant$
DECLARE
    sch  text := pg_catalog.current_setting('plant.schema');
    nms  text[] := pg_catalog.string_to_array(pg_catalog.current_setting('plant.names'), ',');
    ops  text[] := ARRAY['+','-','*','/','%','^','||','<','>','<=','>=','=','<>','~','~~','~~*','!~','!~~','~*','!~*','&','|','#','<<','>>','@>','<@','&&','->','->>','#>','#>>','?'];
    ts   pg_catalog.regtype[] := ARRAY['int2','int4','int8','numeric','float4','float8','text','varchar','bpchar','name','"char"',
                                       'interval','timestamptz','timestamp','date','time','oid','bool','bytea','json','jsonb',
                                       'regclass','regtype','regproc','xid','pg_lsn','inet','int4[]','int8[]','text[]','name[]','oid[]'];
    o text; a pg_catalog.regtype; b pg_catalog.regtype; res pg_catalog.regtype; f text; n int := 0; fn text; r record;
    agg boolean;
BEGIN
    -- Operators.
    FOREACH o IN ARRAY ops LOOP FOREACH a IN ARRAY ts LOOP FOREACH b IN ARRAY ts LOOP
        BEGIN
            EXECUTE pg_catalog.format('SELECT pg_catalog.pg_typeof(NULL::%s OPERATOR(pg_catalog.%s) NULL::%s)', a, o, b) INTO res;
        EXCEPTION WHEN others THEN CONTINUE;
        END;
        n := n OPERATOR(pg_catalog.+) 1; fn := pg_catalog.concat('plant_op_', n);
        BEGIN
            EXECUTE pg_catalog.format('CREATE FUNCTION %I.%I(%s, %s) RETURNS %s LANGUAGE sql IMMUTABLE AS %L',
                                      sch, fn, a, b, res, 'SELECT NULL::' || res::text);
            EXECUTE pg_catalog.format('CREATE OPERATOR %I.%s (LEFTARG = %s, RIGHTARG = %s, FUNCTION = %I.%I)', sch, o, a, b, sch, fn);
        EXCEPTION WHEN others THEN NULL;
        END;
    END LOOP; END LOOP; END LOOP;
    -- Prefix operators (unary minus and friends).
    FOREACH o IN ARRAY ARRAY['-','+','~','@','|/','||/'] LOOP FOREACH a IN ARRAY ts LOOP
        BEGIN
            EXECUTE pg_catalog.format('SELECT pg_catalog.pg_typeof(OPERATOR(pg_catalog.%s) NULL::%s)', o, a) INTO res;
        EXCEPTION WHEN others THEN CONTINUE;
        END;
        n := n OPERATOR(pg_catalog.+) 1; fn := pg_catalog.concat('plant_op_', n);
        BEGIN
            EXECUTE pg_catalog.format('CREATE FUNCTION %I.%I(%s) RETURNS %s LANGUAGE sql IMMUTABLE AS %L', sch, fn, a, res, 'SELECT NULL::' || res::text);
            EXECUTE pg_catalog.format('CREATE OPERATOR %I.%s (RIGHTARG = %s, FUNCTION = %I.%I)', sch, o, a, sch, fn);
        EXCEPTION WHEN others THEN NULL;
        END;
    END LOOP; END LOOP;
    -- Functions the scripts call: every catalog signature of the name (exact), and every one- and
    -- two-argument combination of the types above that resolves to a catalog function (better).
    -- An aggregate name gets planted aggregates, so DISTINCT, ORDER BY and FILTER still parse and the
    -- binding shows in pg_depend instead of as a failed install.
    FOREACH f IN ARRAY nms LOOP
        CONTINUE WHEN f IS NULL OR f OPERATOR(pg_catalog.=) '';
        agg := EXISTS (SELECT FROM pg_catalog.pg_proc p WHERE p.proname OPERATOR(pg_catalog.=) f
                        AND p.pronamespace OPERATOR(pg_catalog.=) 'pg_catalog'::pg_catalog.regnamespace
                        AND p.prokind OPERATOR(pg_catalog.=) 'a');
        IF agg THEN
            FOREACH a IN ARRAY ts LOOP
                BEGIN
                    EXECUTE pg_catalog.format('SELECT pg_catalog.pg_typeof(pg_catalog.%I(x)) FROM (SELECT NULL::%s) t(x)', f, a) INTO res;
                    n := n OPERATOR(pg_catalog.+) 1; fn := pg_catalog.concat('plant_agg_', n);
                    EXECUTE pg_catalog.format('CREATE FUNCTION %I.%I(%s, %s) RETURNS %s LANGUAGE sql IMMUTABLE AS %L', sch, fn, res, a, res, 'SELECT NULL::' || res::text);
                    EXECUTE pg_catalog.format('CREATE AGGREGATE %I.%I(%s) (SFUNC = %I.%I, STYPE = %s)', sch, f, a, sch, fn, res);
                EXCEPTION WHEN others THEN NULL;
                END;
            END LOOP;
            CONTINUE;
        END IF;
        FOR r IN SELECT DISTINCT p.proargtypes::pg_catalog.oid[] AS args, p.prorettype FROM pg_catalog.pg_proc p
                  WHERE p.proname OPERATOR(pg_catalog.=) f AND p.pronamespace OPERATOR(pg_catalog.=) 'pg_catalog'::pg_catalog.regnamespace
                    AND p.prokind OPERATOR(pg_catalog.=) 'f' AND NOT p.proretset AND p.provariadic OPERATOR(pg_catalog.=) 0
                    AND p.prorettype OPERATOR(pg_catalog.<>) ALL (ARRAY['internal','trigger','event_trigger','language_handler','fdw_handler','index_am_handler','tsm_handler','table_am_handler']::pg_catalog.regtype[]::pg_catalog.oid[])
                    AND NOT EXISTS (SELECT FROM pg_catalog.unnest(p.proargtypes) t(x)
                                     WHERE t.x::pg_catalog.regtype::pg_catalog.text OPERATOR(pg_catalog.~) '^(any|internal|cstring)')
        LOOP
            BEGIN
                EXECUTE pg_catalog.format('CREATE FUNCTION %I.%I(%s) RETURNS %s LANGUAGE sql IMMUTABLE AS %L', sch, f,
                    (SELECT pg_catalog.string_agg(x::pg_catalog.regtype::pg_catalog.text, ', ') FROM pg_catalog.unnest(r.args) x),
                    r.prorettype::pg_catalog.regtype, 'SELECT NULL::' || r.prorettype::pg_catalog.regtype::text);
            EXCEPTION WHEN others THEN NULL;
            END;
        END LOOP;
        FOREACH a IN ARRAY ts LOOP
            BEGIN
                EXECUTE pg_catalog.format('SELECT pg_catalog.pg_typeof(pg_catalog.%I(NULL::%s))', f, a) INTO res;
                EXECUTE pg_catalog.format('CREATE FUNCTION %I.%I(%s) RETURNS %s LANGUAGE sql IMMUTABLE AS %L', sch, f, a, res, 'SELECT NULL::' || res::text);
            EXCEPTION WHEN others THEN NULL;
            END;
            FOREACH b IN ARRAY ts LOOP
                BEGIN
                    EXECUTE pg_catalog.format('SELECT pg_catalog.pg_typeof(pg_catalog.%I(NULL::%s, NULL::%s))', f, a, b) INTO res;
                    EXECUTE pg_catalog.format('CREATE FUNCTION %I.%I(%s, %s) RETURNS %s LANGUAGE sql IMMUTABLE AS %L', sch, f, a, b, res, 'SELECT NULL::' || res::text);
                EXCEPTION WHEN others THEN NULL;
                END;
            END LOOP;
        END LOOP;
    END LOOP;
END
$plant$;
INSERT INTO pg_temp.planted
    SELECT 'function', p.oid FROM pg_catalog.pg_proc p
     WHERE p.pronamespace OPERATOR(pg_catalog.=) pg_catalog.current_setting('plant.schema')::pg_catalog.regnamespace
       AND (p.oid) NOT IN (SELECT oid FROM pg_temp.before_plant WHERE cls OPERATOR(pg_catalog.=) 'pg_catalog.pg_proc'::pg_catalog.regclass)
    UNION ALL
    SELECT 'operator', o.oid FROM pg_catalog.pg_operator o
     WHERE o.oprnamespace OPERATOR(pg_catalog.=) pg_catalog.current_setting('plant.schema')::pg_catalog.regnamespace
       AND (o.oid) NOT IN (SELECT oid FROM pg_temp.before_plant WHERE cls OPERATOR(pg_catalog.=) 'pg_catalog.pg_operator'::pg_catalog.regclass);
SELECT pg_catalog.format('planted %s operators and %s functions in %s',
       pg_catalog.count(*) FILTER (WHERE kind OPERATOR(pg_catalog.=) 'operator'),
       pg_catalog.count(*) FILTER (WHERE kind OPERATOR(pg_catalog.=) 'function'), :'schema')
  FROM pg_temp.planted;
