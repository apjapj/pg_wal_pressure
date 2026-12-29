-- pg_wal_pressure 0.1.0: Diagnose, Act and release checks.
--
-- The primary is where WAL is generated, slots retain it and the archiver runs. It names the
-- database-visible cause, not the amount of disk left or a forecast. Detect/Review remain later
-- stages. No table is written and no statement is run.

CREATE FUNCTION @extschema@.wal_pressure()
RETURNS TABLE (
    rank            integer,
    cause           text,
    object          text,
    evidence        text,
    retained_bytes  numeric,
    generated_bytes numeric,
    certainty       text,
    act             text,
    cost            text,
    detail          text
)
LANGUAGE plpgsql
STABLE
SET search_path = @extschema@, pg_catalog, pg_temp
AS $fn$
DECLARE
    slot_row       record;
    sender_row     record;
    archive_row    record;
    req_checkpoints bigint;
    timed_checkpoints bigint;
    wal_bytes_total bigint;
    archive_mode_on text;
    checkpoint_ok boolean := false;
    wal_ok boolean := false;
BEGIN
    IF pg_is_in_recovery() THEN
        rank := 0;
        cause := 'standby has no primary view';
        object := 'standby';
        evidence := 'pg_is_in_recovery() is true';
        certainty := 'not established';
        act := 'run wal_pressure() on the primary';
        cost := 'none';
        detail := 'a standby cannot see the primary slots, archiver or the primary WAL counters; this tool does not fan out';
        RETURN NEXT;
        RETURN;
    END IF;

    FOR slot_row IN
        SELECT s.slot_name, s.slot_type, s.active, s.active_pid, s.wal_status,
               s.restart_lsn,
               pg_wal_lsn_diff(pg_current_wal_lsn(), s.restart_lsn) AS retained,
               (SELECT count(*) FROM pg_stat_replication r
                 WHERE r.pid = s.active_pid) AS senders
          FROM pg_replication_slots s
         WHERE s.restart_lsn IS NOT NULL
           AND pg_wal_lsn_diff(pg_current_wal_lsn(), s.restart_lsn) > 0
         ORDER BY retained DESC, s.slot_name
    LOOP
        rank := 1;
        cause := 'slot holding WAL';
        object := slot_row.slot_name;
        evidence := format('slot_type=%s active=%s active_pid=%s wal_status=%s retained=%s bytes',
                           slot_row.slot_type, slot_row.active,
                           coalesce(slot_row.active_pid::text, 'null'),
                           coalesce(slot_row.wal_status, 'null'), slot_row.retained);
        retained_bytes := slot_row.retained;
        generated_bytes := NULL;
        certainty := 'certain';
        IF slot_row.active OR slot_row.senders > 0 THEN
            act := 'restore or speed up the consumer; no drop while it is active';
            cost := 'the consumer catches up; dropping an active slot is refused';
            detail := 'the retained byte count is certain; whether the consumer is slow or the network is the cause is not established';
        ELSE
            act := format('SELECT pg_drop_replication_slot(%L);', slot_row.slot_name);
            cost := 'the consumer must be rebuilt or resynchronised from a fresh base backup; retained WAL is released';
            detail := 'the slot is inactive and has no walsender; whether it will return is not established';
        END IF;
        RETURN NEXT;
    END LOOP;

    FOR sender_row IN
        SELECT r.application_name, r.state, r.sent_lsn, r.write_lsn, r.flush_lsn,
               r.replay_lsn, r.write_lag, r.flush_lag, r.replay_lag,
               pg_wal_lsn_diff(r.sent_lsn, r.replay_lsn) AS lag
          FROM pg_stat_replication r
         WHERE r.sent_lsn IS NOT NULL AND r.replay_lsn IS NOT NULL
           AND pg_wal_lsn_diff(r.sent_lsn, r.replay_lsn) > 0
         ORDER BY lag DESC, r.application_name
    LOOP
        rank := 2;
        cause := 'standby not consuming';
        object := coalesce(sender_row.application_name, 'unnamed');
        evidence := format('state=%s sent=%s write=%s flush=%s replay=%s write_lag=%s flush_lag=%s replay_lag=%s',
                           coalesce(sender_row.state, 'null'), sender_row.sent_lsn,
                           sender_row.write_lsn, sender_row.flush_lsn, sender_row.replay_lsn,
                           coalesce(sender_row.write_lag::text, 'null'),
                           coalesce(sender_row.flush_lag::text, 'null'),
                           coalesce(sender_row.replay_lag::text, 'null'));
        retained_bytes := NULL;
        generated_bytes := NULL;
        certainty := 'certain';
        act := 'no SQL on the primary; run the standby-side lag cause';
        cost := 'none here; the fix is on the standby or the network';
        detail := 'the LSN gap is certain; whether it is network, standby disk, CPU, a long query or a stopped receiver is not established from the primary';
        RETURN NEXT;
    END LOOP;

    SELECT setting INTO archive_mode_on
      FROM pg_settings WHERE name = 'archive_mode';

    IF archive_mode_on IN ('on', 'always') THEN
        SELECT * INTO archive_row FROM pg_stat_archiver;
        -- failed_count is cumulative, so it only says a failure happened once. The failure is current
        -- only while the archiver's last success is absent or older than the last failure. A later
        -- success, including a timeline history file, clears it; no row may be invented from the
        -- file name.
        IF archive_row.failed_count > 0
           AND archive_row.last_failed_time IS NOT NULL
           AND (archive_row.last_archived_time IS NULL
                OR archive_row.last_failed_time > archive_row.last_archived_time) THEN
            rank := 3;
            cause := 'archive failing';
            object := 'archive';
            evidence := format('failed_count=%s last_failed_wal=%s last_failed_time=%s last_archived_wal=%s last_archived_time=%s',
                               archive_row.failed_count,
                               coalesce(archive_row.last_failed_wal, 'null'),
                               coalesce(archive_row.last_failed_time::text, 'null'),
                               coalesce(archive_row.last_archived_wal, 'null'),
                               coalesce(archive_row.last_archived_time::text, 'null'));
            retained_bytes := NULL;
            generated_bytes := NULL;
            certainty := 'not established';
            act := 'fix the archive route or volume; no SQL is guessed';
            cost := 'archive remains behind until the route works';
            detail := 'the failure count is visible, but the cause (command, permission, archive volume or network) needs the archive fixture; it is not established';
            RETURN NEXT;
        END IF;
    END IF;

    -- Cumulative checkpoint and WAL counters cannot establish a current rate from one sample.
    -- v0.1 does not invent a threshold for them: when the readings succeed and no current slot,
    -- standby or archive fact is present, no row is returned and the healthy answer is reachable.
    -- The readings are still attempted; if one fails the healthy answer is withheld and a
    -- not-established row names the unread prerequisite without claiming a problem.
    BEGIN
        IF current_setting('server_version_num')::integer >= 170000 THEN
            SELECT num_requested, num_timed INTO req_checkpoints, timed_checkpoints
              FROM pg_stat_checkpointer;
        ELSE
            SELECT checkpoints_req, checkpoints_timed INTO req_checkpoints, timed_checkpoints
              FROM pg_stat_bgwriter;
        END IF;
        checkpoint_ok := true;
    EXCEPTION WHEN others THEN
        req_checkpoints := NULL;
        timed_checkpoints := NULL;
        checkpoint_ok := false;
    END;

    BEGIN
        SELECT wal_bytes INTO wal_bytes_total FROM pg_stat_wal;
        wal_ok := true;
    EXCEPTION WHEN others THEN
        wal_bytes_total := NULL;
        wal_ok := false;
    END;

    IF NOT checkpoint_ok THEN
        rank := 4;
        cause := 'checkpoint counters not readable';
        object := 'checkpoint';
        evidence := 'pg_stat_checkpointer or pg_stat_bgwriter could not be read';
        retained_bytes := NULL;
        generated_bytes := NULL;
        certainty := 'not established';
        act := 'no automatic statement; check the view and the role';
        cost := 'none';
        detail := 'one cumulative reading cannot establish a rate, and the reading failed; no problem is claimed and the healthy answer is withheld';
        RETURN NEXT;
    END IF;

    IF NOT wal_ok THEN
        rank := 5;
        cause := 'WAL generation counters not readable';
        object := 'wal generation';
        evidence := 'pg_stat_wal could not be read';
        retained_bytes := NULL;
        generated_bytes := NULL;
        certainty := 'not established';
        act := 'no automatic statement; check the view and the role';
        cost := 'none';
        detail := 'one cumulative reading cannot establish a rate, and the reading failed; no problem is claimed and the healthy answer is withheld';
        RETURN NEXT;
    END IF;

    RETURN;
END
$fn$;

CREATE FUNCTION @extschema@.wal_pressure_text()
RETURNS text
LANGUAGE sql
STABLE
SET search_path = @extschema@, pg_catalog, pg_temp
AS $fn$
    SELECT coalesce(
        (SELECT string_agg(
                    format('%s. %s [%s]: %s; %s (%s)',
                           r.rank, r.cause, r.object, r.evidence, r.detail, r.certainty),
                    E'\n' ORDER BY r.rank, r.object)
           FROM @extschema@.wal_pressure() r),
        'no finding: no current WAL retention, standby gap or archive failure found');
$fn$;

CREATE FUNCTION @extschema@.wal_pressure_command()
RETURNS TABLE (
    rank      integer,
    cause     text,
    object    text,
    command   text,
    cost      text,
    certainty text,
    detail    text
)
LANGUAGE plpgsql
STABLE
SET search_path = @extschema@, pg_catalog, pg_temp
AS $fn$
DECLARE
    r          record;
    slot_row   record;
BEGIN
    FOR r IN SELECT * FROM @extschema@.wal_pressure() ORDER BY rank, object LOOP
        rank := r.rank;
        cause := r.cause;
        object := r.object;
        command := NULL;
        cost := 'none';
        certainty := r.certainty;
        detail := r.detail;

        IF r.cause = 'slot holding WAL' THEN
            SELECT s.active,
                   (SELECT count(*) FROM pg_stat_replication p
                     WHERE p.pid = s.active_pid) AS senders
              INTO slot_row
              FROM pg_replication_slots s
             WHERE s.slot_name = r.object;
            IF slot_row.active OR slot_row.senders > 0 THEN
                command := NULL;
                cost := 'none; restore or speed up the consumer';
                certainty := 'certain';
                detail := 'the slot is active or has a walsender; no drop is offered';
            ELSE
                command := format('SELECT pg_drop_replication_slot(%L);', r.object);
                cost := 'the consumer must be rebuilt or resynchronised from a fresh base backup; retained WAL is released';
                certainty := 'certain';
                detail := 'the slot is inactive with no walsender; use this only if it will not return';
            END IF;
        ELSIF r.cause = 'standby not consuming' THEN
            cost := 'none here; the fix is on the standby or the network';
            certainty := 'not established';
            detail := 'no SQL from the primary: run the standby-side lag cause';
        ELSIF r.cause = 'archive failing' THEN
            cost := 'archive remains behind until the route works';
            certainty := 'not established';
            detail := 'no SQL: fix the archive route or volume; the command text is never printed';
        ELSIF r.cause IN ('checkpoint counters not readable', 'WAL generation counters not readable') THEN
            cost := 'none';
            certainty := 'not established';
            detail := 'no automatic statement; the reading failed and no problem is claimed';
        ELSE
            certainty := 'not established';
            detail := 'no command is proved for this cause';
        END IF;
        RETURN NEXT;
    END LOOP;
END
$fn$;

REVOKE ALL ON FUNCTION @extschema@.wal_pressure() FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.wal_pressure_command() FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.wal_pressure_text() FROM PUBLIC;
