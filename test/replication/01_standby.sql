-- 01_standby.sql: run on the primary while a delayed standby is not consuming.
DO $$
DECLARE
    got_cause text;
    got_certainty text;
    got_object text;
BEGIN
    SELECT cause, certainty, object INTO got_cause, got_certainty, got_object
      FROM wal_pressure() WHERE cause = 'standby not consuming' LIMIT 1;
    IF got_cause IS DISTINCT FROM 'standby not consuming' THEN
        RAISE EXCEPTION 'the standby gap is not named (got %)', coalesce(got_cause, 'no row');
    END IF;
    IF got_certainty IS DISTINCT FROM 'certain' THEN
        RAISE EXCEPTION 'the standby gap certainty is %', coalesce(got_certainty, 'no row');
    END IF;
    IF got_object IS NULL THEN
        RAISE EXCEPTION 'the standby gap has no object';
    END IF;
    RAISE NOTICE 'standby not consuming test passed for %', got_object;
END
$$;
