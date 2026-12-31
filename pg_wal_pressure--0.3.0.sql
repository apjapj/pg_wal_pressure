-- pg_wal_pressure 0.3.0: Diagnose, Act, release checks, Detect and Review, and WAL generation.
--
-- The primary is where WAL is generated, slots retain it and the archiver runs. It names the
-- database-visible cause, not the amount of disk left or a forecast. The 0.1.0 readers write nothing
-- and run no statement. 0.2.0 adds the archive state, forced checkpoints, a sampler with history,
-- and family alerts; only the sampler, the prune and the two alert functions write, and only to the
-- extension's own tables.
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
SET search_path = pg_catalog, pg_temp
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
    max_wal        numeric;
    why            text;
    lag_floor      constant interval := '10 seconds';
    reply_floor    constant interval := '30 seconds';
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

    -- 0.3.0: WAL in flight is not a finding. A healthy logical slot keeps a few hundred KB behind
    -- until the next running-transactions record moves its restart point, and a healthy standby is
    -- milliseconds behind. A slot is a finding when it is inactive (nothing will consume it), when
    -- its WAL is past what max_wal_size keeps (wal_status other than reserved, or retention of at
    -- least max_wal_size), or when its consumer has stopped answering: the walsender's last reply is
    -- at least 30 seconds old. A consumer that is connected but frozen keeps a small gap that never
    -- closes, and its reply age grows until wal_sender_timeout ends it; then the slot is inactive.
    max_wal := pg_size_bytes(current_setting('max_wal_size'));

    FOR slot_row IN
        SELECT s.slot_name, s.slot_type, s.active, s.active_pid, s.wal_status,
               s.restart_lsn,
               pg_wal_lsn_diff(pg_current_wal_lsn(), s.restart_lsn) AS retained,
               (SELECT count(*) FROM pg_stat_replication r
                 WHERE r.pid = s.active_pid) AS senders,
               (SELECT now() - r.reply_time FROM pg_stat_replication r
                 WHERE r.pid = s.active_pid) AS reply_age
          FROM pg_replication_slots s
         WHERE s.restart_lsn IS NOT NULL
           AND pg_wal_lsn_diff(pg_current_wal_lsn(), s.restart_lsn) > 0
         ORDER BY retained DESC, s.slot_name
    LOOP
        IF slot_row.active OR slot_row.senders > 0 THEN
            IF coalesce(slot_row.wal_status, 'reserved') <> 'reserved' THEN
                why := format('wal_status=%s: the slot keeps WAL past max_wal_size', slot_row.wal_status);
            ELSIF slot_row.retained >= max_wal THEN
                why := format('it retains at least max_wal_size (%s bytes)', max_wal);
            ELSIF slot_row.reply_age >= reply_floor THEN
                why := format('its consumer last replied %s ago', date_trunc('second', slot_row.reply_age));
            ELSE
                CONTINUE;
            END IF;
        ELSE
            why := 'the slot is inactive';
        END IF;
        rank := 1;
        cause := 'slot holding WAL';
        object := slot_row.slot_name;
        evidence := format('slot_type=%s active=%s active_pid=%s wal_status=%s retained=%s bytes; %s',
                           slot_row.slot_type, slot_row.active,
                           coalesce(slot_row.active_pid::text, 'null'),
                           coalesce(slot_row.wal_status, 'null'), slot_row.retained, why);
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

    -- A standby is a finding when it is not keeping up with what it was sent: its flush lag is at
    -- least 10 seconds, or it has not replied for 30 seconds with WAL unflushed. A standby in catchup
    -- or backup state right after it connects is not a finding until one of those holds. The flush side, not replay: a standby that has flushed its WAL holds
    -- nothing on the primary, and one delayed on purpose (recovery_min_apply_delay) or with replay
    -- paused is the standby's own question, for the standby-side lag cause. The 0.2.0 alerts use
    -- the same flush basis. When the gap stops closing, the flush lag keeps growing even if the
    -- primary writes nothing more, so a small stuck gap is still reported.
    FOR sender_row IN
        SELECT r.application_name, r.state, r.sent_lsn, r.write_lsn, r.flush_lsn,
               r.replay_lsn, r.write_lag, r.flush_lag, r.replay_lag,
               now() - r.reply_time AS reply_age,
               pg_wal_lsn_diff(r.sent_lsn, r.flush_lsn) AS gap
          FROM pg_stat_replication r
         WHERE r.sent_lsn IS NOT NULL AND r.flush_lsn IS NOT NULL AND r.replay_lsn IS NOT NULL
           AND pg_wal_lsn_diff(r.sent_lsn, r.flush_lsn) > 0
         ORDER BY gap DESC, r.application_name
    LOOP
        IF sender_row.flush_lag >= lag_floor THEN
            why := format('flush lag %s is at least %s', sender_row.flush_lag, lag_floor);
        ELSIF sender_row.reply_age >= reply_floor THEN
            why := format('the standby last replied %s ago', date_trunc('second', sender_row.reply_age));
        ELSE
            CONTINUE;
        END IF;
        rank := 2;
        cause := 'standby not consuming';
        object := coalesce(sender_row.application_name, 'unnamed');
        evidence := format('state=%s sent=%s write=%s flush=%s replay=%s write_lag=%s flush_lag=%s replay_lag=%s; %s',
                           coalesce(sender_row.state, 'null'), sender_row.sent_lsn,
                           sender_row.write_lsn, sender_row.flush_lsn, sender_row.replay_lsn,
                           coalesce(sender_row.write_lag::text, 'null'),
                           coalesce(sender_row.flush_lag::text, 'null'),
                           coalesce(sender_row.replay_lag::text, 'null'), why);
        retained_bytes := NULL;
        generated_bytes := NULL;
        certainty := 'certain';
        act := 'no SQL on the primary; run the standby-side lag cause';
        cost := 'none here; the fix is on the standby or the network';
        detail := 'the unflushed gap is certain; whether it is network, standby disk, CPU or a stopped receiver is not established from the primary';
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
SET search_path = pg_catalog, pg_temp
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
SET search_path = pg_catalog, pg_temp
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

-- 0.2.0 adds four things and changes none of the 0.1.0 readers:
--   * wal_pressure_archive(): the archiver's state in one row, shown even when nothing is waiting:
--     the age of the last successful archive and the files waiting to be archived.
--   * wal_pressure_checkpoints(): whether checkpoints are forced by WAL volume rather than timed,
--     since the counters' reset and between two samples.
--   * a sampler, history and prune (wal_pressure_sample, wal_pressure_snapshot, wal_pressure_history,
--     wal_pressure_prune) and a trend reader (wal_pressure_trend).
--   * family alerts on the wal_pressure channel (wal_pressure_notify, wal_pressure_notify_resolved).
-- Nothing here runs a statement on a user table, reads table rows, or stores query text, a host, a
-- path or a conninfo.

-- The archiver, always one row. pg_stat_archiver is cumulative since its reset; the timestamps order
-- the last failure against the last success, so failing_now follows the 0.1.0 current-state rule.
-- The files waiting are the .ready files in pg_wal/archive_status, read with
-- pg_ls_archive_statusdir(), which needs pg_monitor or an explicit grant; without it the count is
-- NULL and says so, never zero.
CREATE FUNCTION @extschema@.wal_pressure_archive()
RETURNS TABLE (
    archive_mode       text,
    archived_count     bigint,
    last_archived_wal  text,
    last_archived_time timestamptz,
    last_archived_age  interval,
    failed_count       bigint,
    last_failed_wal    text,
    last_failed_time   timestamptz,
    failing_now        boolean,
    ready_files        integer,
    oldest_ready       timestamptz,
    oldest_ready_age   interval,
    stats_reset        timestamptz,
    certainty          text,
    detail             text
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    a          record;
    v_readable boolean;
BEGIN
    SELECT s.setting INTO archive_mode FROM pg_settings s WHERE s.name = 'archive_mode';
    SELECT * INTO a FROM pg_stat_archiver;

    archived_count := a.archived_count;
    last_archived_wal := a.last_archived_wal;
    last_archived_time := a.last_archived_time;
    last_archived_age := now() - a.last_archived_time;
    failed_count := a.failed_count;
    last_failed_wal := a.last_failed_wal;
    last_failed_time := a.last_failed_time;
    stats_reset := a.stats_reset;
    failing_now := archive_mode IN ('on', 'always')
                   AND a.failed_count > 0
                   AND a.last_failed_time IS NOT NULL
                   AND (a.last_archived_time IS NULL OR a.last_failed_time > a.last_archived_time);

    v_readable := has_function_privilege('pg_catalog.pg_ls_archive_statusdir()', 'EXECUTE');
    IF v_readable THEN
        SELECT count(*)::integer, min(d.modification)
          INTO ready_files, oldest_ready
          FROM pg_ls_archive_statusdir() d
         WHERE d.name LIKE '%.ready';
        oldest_ready_age := now() - oldest_ready;
    ELSE
        ready_files := NULL;
        oldest_ready := NULL;
        oldest_ready_age := NULL;
    END IF;

    IF archive_mode NOT IN ('on', 'always') THEN
        certainty := 'certain';
        detail := 'archive_mode is off: nothing is archived and nothing waits for the archiver';
    ELSIF NOT v_readable THEN
        certainty := 'not established';
        detail := 'the files waiting are not counted: EXECUTE on pg_ls_archive_statusdir() (pg_monitor) is missing';
    ELSIF failing_now THEN
        certainty := 'certain';
        detail := format('the last attempt failed and nothing has been archived since; %s file(s) waiting',
                         ready_files);
    ELSIF ready_files = 0 THEN
        certainty := 'certain';
        detail := 'nothing is waiting; the age of the last success is the time since a segment was last completed, not a delay';
    ELSE
        certainty := 'certain';
        detail := format('%s file(s) waiting, the oldest since %s; a short queue is normal right after a segment switch',
                         ready_files, oldest_ready);
    END IF;
    IF archive_mode IN ('on', 'always') AND a.last_archived_time IS NULL THEN
        detail := detail || '; nothing has been archived since the statistics reset';
    END IF;
    RETURN NEXT;
END
$fn$;

COMMENT ON FUNCTION @extschema@.wal_pressure_archive() IS
  'The archiver in one row, even when nothing is piling up: the last success and its age, the last '
  'failure, whether the failure is current, and the files waiting (.ready) with the oldest one''s time. '
  'Read-only.';

-- The checkpoint counters, read for the running major. Internal: used by the sampler and by
-- wal_pressure_checkpoints(). On PostgreSQL 17 and later the counters are in pg_stat_checkpointer,
-- before that in pg_stat_bgwriter. A failed reading returns NULLs.
CREATE FUNCTION @extschema@.wal_pressure_checkpoint_counters(
    OUT timed     bigint,
    OUT requested bigint,
    OUT reset_at  timestamptz
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
BEGIN
    IF current_setting('server_version_num')::integer >= 170000 THEN
        SELECT c.num_timed, c.num_requested, c.stats_reset INTO timed, requested, reset_at
          FROM pg_stat_checkpointer c;
    ELSE
        SELECT b.checkpoints_timed, b.checkpoints_req, b.stats_reset INTO timed, requested, reset_at
          FROM pg_stat_bgwriter b;
    END IF;
EXCEPTION WHEN others THEN
    timed := NULL;
    requested := NULL;
    reset_at := NULL;
END
$fn$;

COMMENT ON FUNCTION @extschema@.wal_pressure_checkpoint_counters() IS
  'Timed and requested checkpoint counts and their reset time, from pg_stat_checkpointer (17 and '
  'later) or pg_stat_bgwriter (14 to 16). NULLs when the view cannot be read. Read-only.';

-- 0.2.0 sample tables. One header per sample with the cumulative counters and the archiver state,
-- and one history row per replication slot and per walsender.
CREATE TABLE @extschema@.wal_pressure_snapshot (
    sampled_at                   timestamptz PRIMARY KEY,
    wal_lsn                      pg_lsn NOT NULL,
    wal_bytes                    numeric,
    wal_reset                    timestamptz,
    checkpoints_timed            bigint,
    checkpoints_requested        bigint,
    checkpointer_reset           timestamptz,
    max_wal_size_bytes           bigint NOT NULL,
    checkpoint_completion_target double precision NOT NULL,
    archive_mode                 text NOT NULL,
    archived_count               bigint,
    failed_count                 bigint,
    last_archived_wal            text,
    last_archived_time           timestamptz,
    last_failed_wal              text,
    last_failed_time             timestamptz,
    archive_failing              boolean NOT NULL,
    ready_files                  integer,
    oldest_ready                 timestamptz,
    gaps                         text[] NOT NULL DEFAULT '{}',
    wal_records                  numeric,
    wal_fpi                      numeric,
    wal_fpi_bytes                numeric,
    statements_reset             timestamptz
);

COMMENT ON TABLE @extschema@.wal_pressure_snapshot IS
  'One row per wal_pressure_sample() call: the current WAL position, the cumulative WAL and checkpoint '
  'counters with their reset times, the checkpoint settings, and the archiver state. gaps names a '
  'reading the sample could not make; an alert that needs it is neither sent nor cleared from it.';

CREATE TABLE @extschema@.wal_pressure_history (
    sampled_at       timestamptz NOT NULL
                     REFERENCES @extschema@.wal_pressure_snapshot(sampled_at) ON DELETE CASCADE,
    kind             text NOT NULL CHECK (kind IN ('slot', 'standby')),
    object           text NOT NULL,
    pid              integer NOT NULL DEFAULT 0,
    slot_type        text,
    active           boolean,
    wal_status       text,
    retained_bytes   numeric,
    state            text,
    sent_lsn         pg_lsn,
    flush_lsn        pg_lsn,
    replay_lsn       pg_lsn,
    flush_gap_bytes  numeric,
    replay_gap_bytes numeric,
    write_lag        interval,
    flush_lag        interval,
    replay_lag       interval,
    PRIMARY KEY (sampled_at, kind, object, pid)
);

COMMENT ON TABLE @extschema@.wal_pressure_history IS
  'Every replication slot (kind slot, object = slot name, pid 0) and every walsender (kind standby, '
  'object = application_name, pid = the walsender) at each sample, with the WAL each retains or has '
  'not confirmed. No client address, host, conninfo or query text is stored.';

REVOKE ALL ON TABLE @extschema@.wal_pressure_snapshot FROM PUBLIC;
REVOKE ALL ON TABLE @extschema@.wal_pressure_history FROM PUBLIC;

SELECT pg_catalog.pg_extension_config_dump('@extschema@.wal_pressure_snapshot', '');
SELECT pg_catalog.pg_extension_config_dump('@extschema@.wal_pressure_history', '');

CREATE FUNCTION @extschema@.wal_pressure_sample(
    p_sampled_at timestamptz DEFAULT NULL
)
RETURNS TABLE (
    sampled_at timestamptz,
    slots      integer,
    senders    integer,
    gaps       text[]
)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_at       timestamptz;
    v_lsn      pg_lsn;
    v_gaps     text[] := '{}';
    v_wal      numeric;
    v_wal_rst  timestamptz;
    v_cp       record;
    v_arch     record;
    v_slots    integer;
    v_senders  integer;
    v_walrow   jsonb;
    v_pgss     text;
    v_pgss_rst timestamptz;
BEGIN
    IF pg_is_in_recovery() THEN
        RAISE EXCEPTION 'wal_pressure_sample: this server is a standby'
          USING ERRCODE = 'read_only_sql_transaction',
                DETAIL = 'A standby cannot see the primary''s slots or archive, and it cannot write the history.',
                HINT = 'Run the sampler on the primary.';
    END IF;

    v_at := coalesce(p_sampled_at, now());
    IF EXISTS (SELECT 1 FROM @extschema@.wal_pressure_snapshot s WHERE s.sampled_at = v_at) THEN
        RAISE EXCEPTION 'wal_pressure_sample: a sample already exists at %', v_at
          USING ERRCODE = 'unique_violation';
    END IF;

    v_lsn := pg_current_wal_lsn();

    BEGIN
        -- to_jsonb: wal_fpi_bytes exists from PostgreSQL 19 only; on 14 to 18 it reads as NULL.
        SELECT w.wal_bytes, w.stats_reset, to_jsonb(w) INTO v_wal, v_wal_rst, v_walrow FROM pg_stat_wal w;
    EXCEPTION WHEN others THEN
        v_wal := NULL;
        v_wal_rst := NULL;
        v_walrow := NULL;
        v_gaps := v_gaps || 'wal: pg_stat_wal could not be read'::text;
    END;

    SELECT * INTO v_cp FROM @extschema@.wal_pressure_checkpoint_counters();
    IF v_cp.timed IS NULL THEN
        v_gaps := v_gaps || 'checkpoint: pg_stat_checkpointer or pg_stat_bgwriter could not be read'::text;
    END IF;

    SELECT * INTO v_arch FROM @extschema@.wal_pressure_archive();
    IF v_arch.archive_mode IN ('on', 'always') AND v_arch.ready_files IS NULL THEN
        v_gaps := v_gaps || 'archive: EXECUTE on pg_ls_archive_statusdir() (pg_monitor) is missing, so waiting files are not counted'::text;
    END IF;

    IF NOT (pg_has_role(current_user, 'pg_read_all_stats', 'MEMBER')
            OR current_setting('is_superuser') = 'on') THEN
        v_gaps := v_gaps || 'standby: pg_read_all_stats is missing, so another role''s walsender LSNs and lag times are not visible'::text;
    END IF;

    -- The top WAL writers in pg_stat_statements, when it is installed here: ids and counts only.
    -- A sampler role granted before 0.3.0 has no INSERT on wal_pressure_statement; the sample then
    -- records the gap instead of failing.
    SELECT n.nspname::text INTO v_pgss
      FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
     WHERE e.extname = 'pg_stat_statements';
    IF v_pgss IS NOT NULL THEN
        IF NOT has_table_privilege('@extschema@.wal_pressure_statement', 'INSERT') THEN
            v_gaps := v_gaps || 'statements: INSERT on wal_pressure_statement is missing, so the top WAL writers are not sampled'::text;
            v_pgss := NULL;
        ELSE
            BEGIN
                EXECUTE format('SELECT stats_reset FROM %I.pg_stat_statements_info', v_pgss) INTO v_pgss_rst;
            EXCEPTION WHEN others THEN
                v_gaps := v_gaps || ('statements: pg_stat_statements could not be read: ' || SQLERRM);
                v_pgss := NULL;
            END;
        END IF;
    END IF;

    INSERT INTO @extschema@.wal_pressure_snapshot (
        sampled_at, wal_lsn, wal_bytes, wal_reset, checkpoints_timed, checkpoints_requested,
        checkpointer_reset, max_wal_size_bytes, checkpoint_completion_target, archive_mode,
        archived_count, failed_count, last_archived_wal, last_archived_time, last_failed_wal,
        last_failed_time, archive_failing, ready_files, oldest_ready, gaps, wal_records, wal_fpi,
        wal_fpi_bytes, statements_reset)
    VALUES (
        v_at, v_lsn, v_wal, v_wal_rst, v_cp.timed, v_cp.requested, v_cp.reset_at,
        pg_size_bytes(current_setting('max_wal_size')),
        current_setting('checkpoint_completion_target')::double precision,
        v_arch.archive_mode, v_arch.archived_count, v_arch.failed_count, v_arch.last_archived_wal,
        v_arch.last_archived_time, v_arch.last_failed_wal, v_arch.last_failed_time,
        coalesce(v_arch.failing_now, false), v_arch.ready_files, v_arch.oldest_ready, v_gaps,
        (v_walrow->>'wal_records')::numeric, (v_walrow->>'wal_fpi')::numeric,
        (v_walrow->>'wal_fpi_bytes')::numeric, v_pgss_rst);

    IF v_pgss IS NOT NULL THEN
        BEGIN
            EXECUTE format(
                'INSERT INTO @extschema@.wal_pressure_statement
                     (sampled_at, dbid, userid, queryid, toplevel, calls, wal_records, wal_fpi, wal_bytes)
                 SELECT $1, s.dbid, s.userid, s.queryid, s.toplevel, s.calls, s.wal_records, s.wal_fpi, s.wal_bytes
                   FROM %I.pg_stat_statements s
                  WHERE s.queryid IS NOT NULL AND s.wal_bytes > 0
                  ORDER BY s.wal_bytes DESC
                  LIMIT 500', v_pgss) USING v_at;
        EXCEPTION WHEN others THEN
            v_gaps := v_gaps || ('statements: the top WAL writers were not sampled: ' || SQLERRM);
        END;
    END IF;

    INSERT INTO @extschema@.wal_pressure_history (
        sampled_at, kind, object, pid, slot_type, active, wal_status, retained_bytes)
    SELECT v_at, 'slot', s.slot_name::text, 0, s.slot_type, s.active, s.wal_status,
           CASE WHEN s.restart_lsn IS NOT NULL
                THEN greatest(pg_wal_lsn_diff(v_lsn, s.restart_lsn), 0) END
      FROM pg_replication_slots s
     ORDER BY s.slot_name;
    GET DIAGNOSTICS v_slots = ROW_COUNT;

    INSERT INTO @extschema@.wal_pressure_history (
        sampled_at, kind, object, pid, state, sent_lsn, flush_lsn, replay_lsn, flush_gap_bytes,
        replay_gap_bytes, write_lag, flush_lag, replay_lag)
    SELECT v_at, 'standby', coalesce(nullif(r.application_name, ''), 'unnamed'), r.pid, r.state,
           r.sent_lsn, r.flush_lsn, r.replay_lsn,
           CASE WHEN r.sent_lsn IS NOT NULL AND r.flush_lsn IS NOT NULL
                THEN greatest(pg_wal_lsn_diff(r.sent_lsn, r.flush_lsn), 0) END,
           CASE WHEN r.sent_lsn IS NOT NULL AND r.replay_lsn IS NOT NULL
                THEN greatest(pg_wal_lsn_diff(r.sent_lsn, r.replay_lsn), 0) END,
           r.write_lag, r.flush_lag, r.replay_lag
      FROM pg_stat_replication r
     ORDER BY r.pid;
    GET DIAGNOSTICS v_senders = ROW_COUNT;

    RETURN QUERY SELECT v_at, v_slots, v_senders, v_gaps;
END
$fn$;

COMMENT ON FUNCTION @extschema@.wal_pressure_sample(timestamptz) IS
  'Record one sample on the primary: the WAL position, the WAL and checkpoint counters, the archiver '
  'state, every slot with the WAL it retains and every walsender with its gaps and lag times. The '
  'only writer of the history. Refused on a standby.';

CREATE FUNCTION @extschema@.wal_pressure_prune(
    p_older_than interval DEFAULT '30 days'
)
RETURNS TABLE (
    snapshots    bigint,
    history_rows bigint
)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_cutoff  timestamptz;
    v_history bigint;
    v_samples bigint;
BEGIN
    IF p_older_than IS NULL OR p_older_than < interval '0' THEN
        RAISE EXCEPTION 'wal_pressure_prune: the interval must not be negative or null'
          USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_cutoff := now() - p_older_than;
    DELETE FROM @extschema@.wal_pressure_history h WHERE h.sampled_at < v_cutoff;
    GET DIAGNOSTICS v_history = ROW_COUNT;
    DELETE FROM @extschema@.wal_pressure_snapshot s WHERE s.sampled_at < v_cutoff;
    GET DIAGNOSTICS v_samples = ROW_COUNT;
    RETURN QUERY SELECT v_samples, v_history;
END
$fn$;

COMMENT ON FUNCTION @extschema@.wal_pressure_prune(interval) IS
  'Delete samples and their history older than the interval and return the rows removed. The default '
  'keeps 30 days. Keep more than the checkpoint window you alert on. Nothing schedules it.';

-- Review: how the WAL each slot retains, and each standby has not flushed, moved across the window.
CREATE FUNCTION @extschema@.wal_pressure_trend(
    p_window interval DEFAULT '1 hour'
)
RETURNS TABLE (
    kind          text,
    object        text,
    samples       bigint,
    first_sample  timestamptz,
    last_sample   timestamptz,
    first_bytes   numeric,
    last_bytes    numeric,
    growth_bytes  numeric,
    bytes_per_hour numeric
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH latest AS (
    SELECT max(s.sampled_at) AS at FROM @extschema@.wal_pressure_snapshot s
),
per_sample AS (
    -- A standby may have several walsenders under one application_name; the worst one counts.
    SELECT h.kind, h.object, h.sampled_at,
           max(CASE WHEN h.kind = 'slot' THEN h.retained_bytes ELSE h.flush_gap_bytes END) AS bytes
      FROM @extschema@.wal_pressure_history h, latest l
     WHERE h.sampled_at >= l.at - coalesce(p_window, interval '1 hour')
     GROUP BY h.kind, h.object, h.sampled_at
),
ends AS (
    SELECT p.kind, p.object, count(*) AS samples,
           min(p.sampled_at) AS first_sample, max(p.sampled_at) AS last_sample,
           (array_agg(p.bytes ORDER BY p.sampled_at))[1] AS first_bytes,
           (array_agg(p.bytes ORDER BY p.sampled_at DESC))[1] AS last_bytes
      FROM per_sample p
     GROUP BY p.kind, p.object
)
SELECT e.kind, e.object, e.samples, e.first_sample, e.last_sample, e.first_bytes, e.last_bytes,
       e.last_bytes - e.first_bytes,
       CASE WHEN e.last_sample > e.first_sample
            THEN round((e.last_bytes - e.first_bytes)
                       / (extract(epoch FROM e.last_sample - e.first_sample) / 3600.0))
       END
  FROM ends e
 ORDER BY e.last_bytes - e.first_bytes DESC NULLS LAST, e.kind, e.object;
$fn$;

COMMENT ON FUNCTION @extschema@.wal_pressure_trend(interval) IS
  'For each slot (retained WAL) and standby (WAL sent but not flushed) in the window ending at the '
  'latest sample: the first and last value, the growth and the growth per hour. Evidence, not a '
  'forecast. Read-only.';

-- Whether checkpoints are forced by WAL volume rather than timed. Two bases, one row each:
--   * since reset: the live cumulative counters since their reset. Always available.
--   * sampled: the change between the earliest sample in the window and the latest one, with the
--     WAL written measured from the sampled WAL positions. Needs two samples and no counter reset
--     between them.
-- A requested checkpoint has several sources: WAL reaching the max_wal_size trigger, a CHECKPOINT
-- command, a base backup, CREATE DATABASE, a restart. The counters do not say which. The WAL written
-- does: PostgreSQL requests a checkpoint when the WAL since the last one reaches
-- max_wal_size / (1 + checkpoint_completion_target), so requested checkpoints that WAL volume
-- explains are forced by load; requested checkpoints with little WAL behind them are not.
CREATE FUNCTION @extschema@.wal_pressure_checkpoints(
    p_window interval DEFAULT '1 hour'
)
RETURNS TABLE (
    basis               text,
    window_start        timestamptz,
    window_end          timestamptz,
    timed               bigint,
    requested           bigint,
    requested_pct       numeric,
    wal_bytes           numeric,
    trigger_bytes       numeric,
    wal_per_requested   numeric,
    checkpoint_interval interval,
    verdict             text,
    certainty           text,
    act                 text,
    cost                text,
    detail              text
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_cp      record;
    v_wal     numeric;
    v_wal_rst timestamptz;
    v_max     bigint;
    v_cct     double precision;
    v_first   record;
    v_last    record;
    v_note    text;
BEGIN
    v_max := pg_size_bytes(current_setting('max_wal_size'));
    v_cct := current_setting('checkpoint_completion_target')::double precision;

    -- since reset
    SELECT * INTO v_cp FROM @extschema@.wal_pressure_checkpoint_counters();
    BEGIN
        SELECT w.wal_bytes, w.stats_reset INTO v_wal, v_wal_rst FROM pg_stat_wal w;
    EXCEPTION WHEN others THEN
        v_wal := NULL;
        v_wal_rst := NULL;
    END;
    v_note := NULL;
    -- pg_stat_wal and the checkpoint counters reset separately. Their WAL byte count covers the same
    -- span only when the two resets are close together.
    IF v_wal IS NOT NULL AND (v_wal_rst IS NULL OR v_cp.reset_at IS NULL
                              OR abs(extract(epoch FROM v_wal_rst - v_cp.reset_at)) > 60) THEN
        v_note := 'pg_stat_wal and the checkpoint counters were reset at different times, so the WAL written over the span is not established';
        v_wal := NULL;
    END IF;
    RETURN QUERY
      SELECT 'since reset'::text, v_cp.reset_at, now(), c.*
        FROM @extschema@.wal_pressure_checkpoint_verdict(
               v_cp.timed, v_cp.requested, v_wal, v_max, v_cct, now() - v_cp.reset_at, v_note) c;

    -- sampled
    BEGIN
        SELECT * INTO v_last FROM @extschema@.wal_pressure_snapshot s ORDER BY s.sampled_at DESC LIMIT 1;
        -- With no latest sample the comparison is NULL and no row is found; both records are then NULLs.
        SELECT * INTO v_first
          FROM @extschema@.wal_pressure_snapshot s
         WHERE s.sampled_at >= v_last.sampled_at - coalesce(p_window, interval '1 hour')
           AND s.sampled_at < v_last.sampled_at
           AND s.checkpointer_reset IS NOT DISTINCT FROM v_last.checkpointer_reset
           AND s.checkpoints_timed IS NOT NULL
         ORDER BY s.sampled_at
         LIMIT 1;
    EXCEPTION WHEN insufficient_privilege THEN
        basis := 'sampled';
        verdict := 'not established';
        certainty := 'not established';
        act := NULL;
        cost := 'none';
        detail := 'SELECT on wal_pressure_snapshot is missing, so the sampled window cannot be read';
        RETURN NEXT;
        RETURN;
    END;
    IF v_last.sampled_at IS NULL OR v_first.sampled_at IS NULL OR v_last.checkpoints_timed IS NULL THEN
        basis := 'sampled';
        window_start := v_first.sampled_at;
        window_end := v_last.sampled_at;
        verdict := 'not established';
        certainty := 'not established';
        act := NULL;
        cost := 'none';
        detail := 'needs two samples within the window with readable checkpoint counters and no counter reset between them';
        RETURN NEXT;
        RETURN;
    END IF;
    RETURN QUERY
      SELECT 'sampled'::text, v_first.sampled_at, v_last.sampled_at, c.*
        FROM @extschema@.wal_pressure_checkpoint_verdict(
               v_last.checkpoints_timed - v_first.checkpoints_timed,
               v_last.checkpoints_requested - v_first.checkpoints_requested,
               greatest(pg_wal_lsn_diff(v_last.wal_lsn, v_first.wal_lsn), 0),
               v_last.max_wal_size_bytes, v_last.checkpoint_completion_target,
               v_last.sampled_at - v_first.sampled_at, NULL) c;
END
$fn$;

COMMENT ON FUNCTION @extschema@.wal_pressure_checkpoints(interval) IS
  'Whether checkpoints are forced by WAL volume rather than timed: one row since the counters'' reset, '
  'one row between the earliest sample in the window and the latest. The verdict compares the WAL '
  'written per requested checkpoint with the max_wal_size trigger. The Act is printed, never run.';

-- The verdict rule, shared by both bases. Internal.
CREATE FUNCTION @extschema@.wal_pressure_checkpoint_verdict(
    p_timed     bigint,
    p_requested bigint,
    p_wal       numeric,
    p_max_wal   bigint,
    p_cct       double precision,
    p_span      interval,
    p_note      text
)
RETURNS TABLE (
    timed               bigint,
    requested           bigint,
    requested_pct       numeric,
    wal_bytes           numeric,
    trigger_bytes       numeric,
    wal_per_requested   numeric,
    checkpoint_interval interval,
    verdict             text,
    certainty           text,
    act                 text,
    cost                text,
    detail              text
)
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_total   bigint;
    v_trigger numeric;
BEGIN
    v_trigger := round(p_max_wal::numeric / (1 + p_cct)::numeric);
    timed := p_timed;
    requested := p_requested;
    wal_bytes := p_wal;
    trigger_bytes := v_trigger;
    act := NULL;
    cost := 'none';
    IF p_timed IS NULL OR p_requested IS NULL THEN
        verdict := 'not established';
        certainty := 'not established';
        detail := 'the checkpoint counters could not be read';
        RETURN NEXT;
        RETURN;
    END IF;
    v_total := p_timed + p_requested;
    requested_pct := CASE WHEN v_total > 0 THEN round(100.0 * p_requested / v_total, 1) END;
    wal_per_requested := CASE WHEN p_requested > 0 AND p_wal IS NOT NULL
                              THEN round(p_wal / p_requested) END;
    checkpoint_interval := CASE WHEN v_total > 0 THEN p_span / v_total END;

    IF v_total = 0 THEN
        verdict := 'no checkpoint';
        certainty := 'certain';
        detail := 'no checkpoint was counted over the span';
    ELSIF p_requested = 0 THEN
        verdict := 'timed';
        certainty := 'certain';
        detail := 'every checkpoint over the span was timed (a timed count includes checkpoints skipped on an idle server)';
    ELSIF p_requested <= p_timed THEN
        verdict := 'mostly timed';
        certainty := 'certain';
        detail := format('%s of %s checkpoints were requested; most were timed', p_requested, v_total);
    ELSIF p_wal IS NULL THEN
        verdict := 'mostly requested';
        certainty := 'not established';
        detail := format('%s of %s checkpoints were requested; without the WAL written over the span, WAL volume cannot be told from CHECKPOINT commands, base backups or CREATE DATABASE',
                         p_requested, v_total);
    ELSIF p_wal >= 0.5 * p_requested * v_trigger THEN
        verdict := 'forced by load';
        certainty := 'derived';
        act := format('ALTER SYSTEM SET max_wal_size = %L; SELECT pg_reload_conf();',
                      pg_size_pretty(2 * p_max_wal));
        cost := 'no restart; pg_wal may grow to the new size between checkpoints, and crash recovery may replay up to that much WAL';
        detail := format('%s of %s checkpoints were requested and the WAL written (%s) explains them: about %s per requested checkpoint against a trigger of %s (max_wal_size / (1 + checkpoint_completion_target)); a CHECKPOINT command or a base backup can still be among them',
                         p_requested, v_total, pg_size_pretty(p_wal),
                         pg_size_pretty(round(p_wal / p_requested)),
                         pg_size_pretty(v_trigger));
    ELSE
        verdict := 'requested, not by WAL volume';
        certainty := 'derived';
        detail := format('%s of %s checkpoints were requested but only %s of WAL was written, too little to reach the trigger of %s that often; CHECKPOINT commands, base backups, CREATE DATABASE or restarts requested them',
                         p_requested, v_total, pg_size_pretty(p_wal),
                         pg_size_pretty(v_trigger));
    END IF;
    IF p_note IS NOT NULL THEN
        detail := detail || '; ' || p_note;
    END IF;
    RETURN NEXT;
END
$fn$;

COMMENT ON FUNCTION @extschema@.wal_pressure_checkpoint_verdict(bigint, bigint, numeric, bigint, double precision, interval, text) IS
  'The forced-checkpoint rule shared by both bases of wal_pressure_checkpoints(): requested checkpoints '
  'are forced by load when they outnumber timed ones and the WAL written is at least half of '
  'requested x max_wal_size / (1 + checkpoint_completion_target). Pure; reads nothing.';

-- Detect. One standing alert per (alert, object). The slot and standby alerts escalate on doubling
-- rungs measured against the value at the last notification: a slot from 1 GiB retained (1, 2, 4,
-- 8 GiB ...), a standby from 30 seconds of flush lag (30 s, 1 min, 2 min ...). The archive and
-- checkpoint alerts are binary. Both alert functions read the latest sample, never the live views.
CREATE TABLE @extschema@.wal_pressure_alert (
    alert          text NOT NULL CHECK (alert IN ('slot holding WAL', 'standby not consuming',
                                                  'archive failing', 'checkpoints forced by load')),
    object         text NOT NULL,
    subject        text NOT NULL,
    level          integer NOT NULL,
    notified_value numeric,
    peak_value     numeric,
    first_seen     timestamptz NOT NULL,
    last_notified  timestamptz NOT NULL,
    PRIMARY KEY (alert, object)
);

COMMENT ON TABLE @extschema@.wal_pressure_alert IS
  'WAL alerts currently standing: the incident state, not a history. notified_value is the measured '
  'value at the last notification (bytes for a slot, seconds for a standby), against which the next '
  'rung is doubled; peak_value is the highest value seen.';

REVOKE ALL ON TABLE @extschema@.wal_pressure_alert FROM PUBLIC;

CREATE FUNCTION @extschema@.wal_pressure_notify(
    p_window interval DEFAULT '1 hour'
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    c         record;
    a         record;
    v_last    record;
    v_cp      record;
    v_level   integer;
    v_prev    integer;
    v_subject text;
    v_count   bigint := 0;
BEGIN
    IF pg_is_in_recovery() THEN
        RAISE EXCEPTION 'wal_pressure_notify: this server is a standby'
          USING ERRCODE = 'read_only_sql_transaction', HINT = 'Run the alerts on the primary.';
    END IF;
    SELECT * INTO v_last FROM @extschema@.wal_pressure_snapshot s ORDER BY s.sampled_at DESC LIMIT 1;
    IF v_last.sampled_at IS NULL THEN
        RETURN 0;
    END IF;
    SELECT * INTO v_cp FROM @extschema@.wal_pressure_checkpoints(p_window) x WHERE x.basis = 'sampled';

    FOR c IN
        SELECT 'slot holding WAL'::text AS alert, h.object, h.retained_bytes AS value,
               h.retained_bytes, NULL::numeric AS flush_lag_seconds, h.slot_type, h.active, h.wal_status
          FROM @extschema@.wal_pressure_history h
         WHERE h.sampled_at = v_last.sampled_at AND h.kind = 'slot'
           AND h.retained_bytes >= 1073741824
        UNION ALL
        SELECT 'standby not consuming', h.object, max(extract(epoch FROM h.flush_lag))::numeric,
               NULL, max(extract(epoch FROM h.flush_lag))::numeric, NULL, NULL, NULL
          FROM @extschema@.wal_pressure_history h
         WHERE h.sampled_at = v_last.sampled_at AND h.kind = 'standby'
         GROUP BY h.object
        HAVING max(extract(epoch FROM h.flush_lag)) >= 30
        UNION ALL
        SELECT 'archive failing', 'archive', NULL, NULL, NULL, NULL, NULL, NULL
         WHERE v_last.archive_failing
        UNION ALL
        SELECT 'checkpoints forced by load', 'checkpoints', NULL, NULL, NULL, NULL, NULL, NULL
         WHERE v_cp.verdict = 'forced by load'
        ORDER BY 1, 2
    LOOP
        v_subject := CASE c.alert
                       WHEN 'slot holding WAL' THEN format('wal slot holding WAL %s', c.object)
                       WHEN 'standby not consuming' THEN format('wal standby not consuming %s', c.object)
                       WHEN 'archive failing' THEN 'wal archive failing'
                       ELSE 'wal checkpoints forced by load' END;

        SELECT * INTO a FROM @extschema@.wal_pressure_alert x
         WHERE x.alert = c.alert AND x.object = c.object;
        IF NOT FOUND THEN
            v_level := 1;
            v_prev := NULL;
            INSERT INTO @extschema@.wal_pressure_alert
                (alert, object, subject, level, notified_value, peak_value, first_seen, last_notified)
            VALUES (c.alert, c.object, v_subject, 1, c.value, c.value, now(), now());
        ELSIF c.value IS NOT NULL AND a.notified_value IS NOT NULL
              AND c.value >= 2 * a.notified_value THEN
            v_level := a.level + 1;
            v_prev := a.level;
            v_subject := a.subject;
            UPDATE @extschema@.wal_pressure_alert x
               SET level = v_level, notified_value = c.value,
                   peak_value = greatest(x.peak_value, c.value), last_notified = now()
             WHERE x.alert = c.alert AND x.object = c.object;
        ELSE
            UPDATE @extschema@.wal_pressure_alert x
               SET peak_value = greatest(x.peak_value, c.value)
             WHERE x.alert = c.alert AND x.object = c.object;
            CONTINUE;
        END IF;

        PERFORM pg_notify('wal_pressure', json_build_object(
            'tool',                  'pg_wal_pressure',
            'channel',               'wal_pressure',
            'event',                 'alerting',
            'subject',               v_subject,
            'sampled_at',            now(),
            'level',                 v_level,
            'previous_level',        v_prev,
            'alert',                 c.alert,
            'object',                c.object,
            'retained_bytes',        c.retained_bytes,
            'flush_lag_seconds',     c.flush_lag_seconds,
            'slot_type',             c.slot_type,
            'active',                c.active,
            'wal_status',            c.wal_status,
            'ready_files',           CASE WHEN c.alert = 'archive failing' THEN v_last.ready_files END,
            'last_failed_time',      CASE WHEN c.alert = 'archive failing' THEN v_last.last_failed_time END,
            'last_archived_time',    CASE WHEN c.alert = 'archive failing' THEN v_last.last_archived_time END,
            'checkpoints_requested', CASE WHEN c.alert = 'checkpoints forced by load' THEN v_cp.requested END,
            'checkpoints_timed',     CASE WHEN c.alert = 'checkpoints forced by load' THEN v_cp.timed END,
            'sample_time',           v_last.sampled_at
        )::text);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END
$fn$;

COMMENT ON FUNCTION @extschema@.wal_pressure_notify(interval) IS
  'Send alerting on the wal_pressure channel for each new problem in the latest sample, and again when '
  'a slot''s retained WAL or a standby''s flush lag has doubled since the last notification. Slot from '
  '1 GiB, standby from 30 s of flush lag, archive failing and checkpoints forced by load. No query text.';

CREATE FUNCTION @extschema@.wal_pressure_notify_resolved(
    p_window interval DEFAULT '1 hour'
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    a        record;
    v_last   record;
    v_cp     record;
    v_bytes  numeric;
    v_lag    numeric;
    v_gap    numeric;
    v_found  boolean;
    v_clear  boolean;
    v_reason text;
    v_count  bigint := 0;
BEGIN
    IF pg_is_in_recovery() THEN
        RAISE EXCEPTION 'wal_pressure_notify_resolved: this server is a standby'
          USING ERRCODE = 'read_only_sql_transaction', HINT = 'Run the alerts on the primary.';
    END IF;
    SELECT * INTO v_last FROM @extschema@.wal_pressure_snapshot s ORDER BY s.sampled_at DESC LIMIT 1;
    IF v_last.sampled_at IS NULL THEN
        RETURN 0;
    END IF;
    SELECT * INTO v_cp FROM @extschema@.wal_pressure_checkpoints(p_window) x WHERE x.basis = 'sampled';

    FOR a IN SELECT * FROM @extschema@.wal_pressure_alert ORDER BY alert, object LOOP
        v_clear := false;
        v_reason := NULL;
        IF a.alert = 'slot holding WAL' THEN
            SELECT h.retained_bytes INTO v_bytes
              FROM @extschema@.wal_pressure_history h
             WHERE h.sampled_at = v_last.sampled_at AND h.kind = 'slot' AND h.object = a.object;
            IF NOT FOUND THEN
                v_clear := true;
                v_reason := 'the slot is gone';
            ELSIF v_bytes IS NULL OR v_bytes < 536870912 THEN
                -- Half the onset rung, so a slot hovering at 1 GiB does not flap.
                v_clear := true;
                v_reason := 'the slot retains less than 512 MiB';
            END IF;
        ELSIF a.alert = 'standby not consuming' THEN
            SELECT count(*) > 0, max(extract(epoch FROM h.flush_lag)), max(h.flush_gap_bytes)
              INTO v_found, v_lag, v_gap
              FROM @extschema@.wal_pressure_history h
             WHERE h.sampled_at = v_last.sampled_at AND h.kind = 'standby' AND h.object = a.object;
            IF NOT v_found THEN
                v_clear := true;
                v_reason := 'no walsender for this standby; a slot it leaves behind is the slot alert';
            ELSIF v_lag IS NULL AND v_gap = 0 THEN
                -- PostgreSQL resets the lag times to NULL once a standby has caught up and goes quiet.
                v_clear := true;
                v_reason := 'the standby has flushed everything it was sent';
            ELSIF v_lag IS NOT NULL AND v_lag < 15 THEN
                v_clear := true;
                v_reason := 'the flush lag is under 15 seconds';
            END IF;
        ELSIF a.alert = 'archive failing' THEN
            IF NOT v_last.archive_failing THEN
                v_clear := true;
                v_reason := CASE WHEN v_last.archive_mode NOT IN ('on', 'always')
                                 THEN 'archive_mode is off'
                                 ELSE 'a file was archived after the last failure' END;
            END IF;
        ELSIF a.alert = 'checkpoints forced by load' THEN
            IF v_cp.certainty IS DISTINCT FROM 'not established'
               AND v_cp.verdict IS DISTINCT FROM 'forced by load' THEN
                v_clear := true;
                v_reason := format('the window''s checkpoints are no longer forced by load (%s)', v_cp.verdict);
            END IF;
        END IF;

        IF NOT v_clear THEN
            CONTINUE;
        END IF;

        DELETE FROM @extschema@.wal_pressure_alert x WHERE x.alert = a.alert AND x.object = a.object;
        PERFORM pg_notify('wal_pressure', json_build_object(
            'tool',                  'pg_wal_pressure',
            'channel',               'wal_pressure',
            'event',                 'cleared',
            'subject',               a.subject,
            'sampled_at',            now(),
            'level',                 a.level,
            'alert',                 a.alert,
            'object',                a.object,
            'peak_value',            a.peak_value,
            'first_seen',            a.first_seen,
            'reason',                v_reason,
            'sample_time',           v_last.sampled_at
        )::text);
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END
$fn$;

COMMENT ON FUNCTION @extschema@.wal_pressure_notify_resolved(interval) IS
  'Send cleared once for each standing alert the latest sample shows is over: the slot is gone or '
  'retains under 512 MiB, the standby flushed or is gone, a file was archived after the failure, or '
  'the window''s checkpoints are no longer forced. A missing reading does not clear.';

REVOKE ALL ON FUNCTION @extschema@.wal_pressure_archive() FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.wal_pressure_checkpoint_counters() FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.wal_pressure_sample(timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.wal_pressure_prune(interval) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.wal_pressure_trend(interval) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.wal_pressure_checkpoints(interval) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.wal_pressure_checkpoint_verdict(bigint, bigint, numeric, bigint, double precision, interval, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.wal_pressure_notify(interval) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.wal_pressure_notify_resolved(interval) FROM PUBLIC;

-- 0.3.0, why there is suddenly more WAL. Three readers over the sampler's history:
--   * wal_pressure_generation(): the WAL written per second over a recent window against the
--     server's own normal level (the median of the earlier sampled intervals), the share of WAL
--     records that are full-page images in each, and the checkpoints in each. A full-page image is
--     written the first time a page changes after a checkpoint, so more checkpoints mean more of them.
--     PostgreSQL 19 counts full-page image bytes (pg_stat_wal.wal_fpi_bytes); 14 to 18 count only the
--     images, so their byte share is NULL, never estimated.
--   * wal_pressure_writers(): the statements that wrote the most WAL, from pg_stat_statements when it
--     is installed: since its reset, or between two samples.
-- The sampler stores the counters and, for pg_stat_statements, the ids and WAL counts of the top
-- writers; never query text. The text is read live from pg_stat_statements when shown.

CREATE TABLE @extschema@.wal_pressure_statement (
    sampled_at  timestamptz NOT NULL
                REFERENCES @extschema@.wal_pressure_snapshot(sampled_at) ON DELETE CASCADE,
    dbid        oid NOT NULL,
    userid      oid NOT NULL,
    queryid     bigint NOT NULL,
    toplevel    boolean NOT NULL,
    calls       bigint,
    wal_records numeric,
    wal_fpi     numeric,
    wal_bytes   numeric,
    PRIMARY KEY (sampled_at, dbid, userid, queryid, toplevel)
);

COMMENT ON TABLE @extschema@.wal_pressure_statement IS
  'The top WAL writers in pg_stat_statements at each sample (at most 500, by wal_bytes): ids and '
  'cumulative counts only, no query text.';

REVOKE ALL ON TABLE @extschema@.wal_pressure_statement FROM PUBLIC;
SELECT pg_catalog.pg_extension_config_dump('@extschema@.wal_pressure_statement', '');

CREATE FUNCTION @extschema@.wal_pressure_generation(
    p_window   interval DEFAULT '1 hour',
    p_baseline interval DEFAULT '7 days'
)
RETURNS TABLE (
    window_start              timestamptz,
    window_end                timestamptz,
    window_bytes              numeric,
    window_bytes_per_second   numeric,
    baseline_intervals        bigint,
    baseline_bytes_per_second numeric,
    baseline_p95              numeric,
    ratio                     numeric,
    window_fpi_share          numeric,
    baseline_fpi_share        numeric,
    window_fpi_byte_share     numeric,
    baseline_fpi_byte_share   numeric,
    window_checkpoints        bigint,
    baseline_checkpoints_per_hour numeric,
    verdict                   text,
    certainty                 text,
    detail                    text
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_last   timestamptz;
    w        record;
    v_min_intervals constant integer := 6;
BEGIN
    IF p_window IS NULL OR p_window <= interval '0' OR p_baseline IS NULL OR p_baseline <= p_window THEN
        RAISE EXCEPTION 'wal_pressure_generation: the window must be positive and shorter than the baseline'
          USING ERRCODE = 'invalid_parameter_value';
    END IF;
    SELECT max(s.sampled_at) INTO v_last FROM @extschema@.wal_pressure_snapshot s;

    -- One interval per pair of consecutive samples whose WAL and checkpoint counters were not reset
    -- in between. An interval belongs to the window when it ends inside it.
    WITH iv AS (
        SELECT x.sampled_at AS ends,
               extract(epoch FROM x.sampled_at - x.prev_at) AS seconds,
               x.wal_bytes - x.prev_bytes AS bytes,
               x.wal_records - x.prev_records AS records,
               x.wal_fpi - x.prev_fpi AS fpi,
               x.wal_fpi_bytes - x.prev_fpi_bytes AS fpi_bytes,
               CASE WHEN x.checkpointer_reset IS NOT DISTINCT FROM x.prev_cp_reset
                    THEN (x.checkpoints_timed + x.checkpoints_requested)
                         - (x.prev_timed + x.prev_requested) END AS checkpoints,
               x.prev_at AS starts,
               x.sampled_at > v_last - p_window AS in_window
          FROM (SELECT s.*,
                       lag(s.sampled_at) OVER o AS prev_at,
                       lag(s.wal_bytes) OVER o AS prev_bytes,
                       lag(s.wal_records) OVER o AS prev_records,
                       lag(s.wal_fpi) OVER o AS prev_fpi,
                       lag(s.wal_fpi_bytes) OVER o AS prev_fpi_bytes,
                       lag(s.wal_reset) OVER o AS prev_reset,
                       lag(s.checkpoints_timed) OVER o AS prev_timed,
                       lag(s.checkpoints_requested) OVER o AS prev_requested,
                       lag(s.checkpointer_reset) OVER o AS prev_cp_reset
                  FROM @extschema@.wal_pressure_snapshot s
                 WHERE s.sampled_at >= v_last - p_baseline
                WINDOW o AS (ORDER BY s.sampled_at)) x
         WHERE x.prev_at IS NOT NULL
           AND x.wal_bytes IS NOT NULL AND x.prev_bytes IS NOT NULL
           AND x.wal_reset IS NOT DISTINCT FROM x.prev_reset
           AND x.wal_bytes >= x.prev_bytes
           AND x.sampled_at > x.prev_at
    )
    SELECT min(i.starts) FILTER (WHERE i.in_window) AS st,
           max(i.ends) FILTER (WHERE i.in_window) AS en,
           sum(i.bytes) FILTER (WHERE i.in_window) AS bytes,
           sum(i.seconds) FILTER (WHERE i.in_window) AS seconds,
           sum(i.fpi) FILTER (WHERE i.in_window)
             / nullif(sum(i.records) FILTER (WHERE i.in_window AND i.fpi IS NOT NULL), 0) AS fpi_share,
           sum(i.fpi_bytes) FILTER (WHERE i.in_window)
             / nullif(sum(i.bytes) FILTER (WHERE i.in_window AND i.fpi_bytes IS NOT NULL), 0) AS fpi_byte_share,
           sum(i.checkpoints) FILTER (WHERE i.in_window) AS checkpoints,
           count(*) FILTER (WHERE i.in_window) AS n,
           count(*) FILTER (WHERE NOT i.in_window) AS b_n,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY i.bytes / i.seconds) FILTER (WHERE NOT i.in_window) AS b_median,
           percentile_cont(0.95) WITHIN GROUP (ORDER BY i.bytes / i.seconds) FILTER (WHERE NOT i.in_window) AS b_p95,
           sum(i.fpi) FILTER (WHERE NOT i.in_window)
             / nullif(sum(i.records) FILTER (WHERE NOT i.in_window AND i.fpi IS NOT NULL), 0) AS b_fpi_share,
           sum(i.fpi_bytes) FILTER (WHERE NOT i.in_window)
             / nullif(sum(i.bytes) FILTER (WHERE NOT i.in_window AND i.fpi_bytes IS NOT NULL), 0) AS b_fpi_byte_share,
           sum(i.checkpoints) FILTER (WHERE NOT i.in_window) / nullif(sum(i.seconds) FILTER (WHERE NOT i.in_window) / 3600.0, 0) AS b_cp_per_hour
      INTO w FROM iv i;

    window_start := w.st;
    window_end := w.en;
    window_bytes := w.bytes;
    window_bytes_per_second := round(w.bytes / nullif(w.seconds, 0), 1);
    baseline_intervals := w.b_n;
    baseline_bytes_per_second := round(w.b_median::numeric, 1);
    baseline_p95 := round(w.b_p95::numeric, 1);
    ratio := round(window_bytes_per_second / nullif(baseline_bytes_per_second, 0), 2);
    window_fpi_share := round(w.fpi_share, 3);
    baseline_fpi_share := round(w.b_fpi_share, 3);
    window_fpi_byte_share := round(w.fpi_byte_share, 3);
    baseline_fpi_byte_share := round(w.b_fpi_byte_share, 3);
    window_checkpoints := w.checkpoints;
    baseline_checkpoints_per_hour := round(w.b_cp_per_hour, 2);

    IF v_last IS NULL OR w.n = 0 THEN
        verdict := 'not established';
        certainty := 'not established';
        detail := 'no two samples inside the window; run wal_pressure_sample() regularly (every minute to every 15 minutes)';
    ELSIF w.b_n < v_min_intervals THEN
        verdict := 'not established';
        certainty := 'not established';
        detail := format('only %s sampled intervals before the window; a normal level needs at least %s', w.b_n, v_min_intervals);
    ELSIF window_bytes_per_second >= 2 * w.b_median AND window_bytes_per_second > w.b_p95 THEN
        verdict := 'above normal';
        certainty := 'certain';
        detail := concat_ws('; ',
            format('WAL is written at %s per second, %s times the normal %s per second',
                   pg_size_pretty(window_bytes_per_second), ratio, pg_size_pretty(baseline_bytes_per_second)),
            CASE WHEN w.fpi_share IS NOT NULL AND w.b_fpi_share IS NOT NULL
                      AND w.fpi_share >= 1.5 * w.b_fpi_share AND w.fpi_share >= 0.05
                 THEN format('full-page images are %s%% of records against a normal %s%%, which points at checkpoints (%s in the window, normally %s per hour)',
                             round(100 * w.fpi_share, 1), round(100 * w.b_fpi_share, 1),
                             coalesce(w.checkpoints::text, 'unknown'), coalesce(baseline_checkpoints_per_hour::text, 'unknown')) END,
            'the statements that wrote it: wal_pressure_writers(window)');
    ELSE
        verdict := 'normal';
        certainty := 'certain';
        detail := format('WAL is written at %s per second; the normal level is %s per second (95th percentile %s)',
                         pg_size_pretty(coalesce(window_bytes_per_second, 0)),
                         pg_size_pretty(baseline_bytes_per_second), pg_size_pretty(baseline_p95));
    END IF;
    RETURN NEXT;
END
$fn$;

COMMENT ON FUNCTION @extschema@.wal_pressure_generation(interval, interval) IS
  'WAL written per second over the window against the median of the sampled intervals before it '
  '(the server''s own normal level), with the full-page image share and checkpoints of each. '
  '"above normal" needs at least twice the median and more than its 95th percentile.';

CREATE FUNCTION @extschema@.wal_pressure_writers(
    p_window interval DEFAULT NULL,
    p_limit  integer DEFAULT 10
)
RETURNS TABLE (
    rank        integer,
    basis       text,
    database    text,
    role        text,
    queryid     bigint,
    calls       numeric,
    wal_bytes   numeric,
    wal_fpi     numeric,
    wal_records numeric,
    share       numeric,
    since       timestamptz,
    until       timestamptz,
    query       text,
    detail      text
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_schema text;
    v_last   record;
    v_first_at timestamptz;
    v_floor  numeric;
    v_full   boolean;
    v_total  numeric;
    r        record;
    v_rank   integer := 0;
BEGIN
    IF p_limit IS NULL OR p_limit < 1 THEN
        RAISE EXCEPTION 'wal_pressure_writers: the limit must be at least 1'
          USING ERRCODE = 'invalid_parameter_value';
    END IF;
    SELECT n.nspname::text INTO v_schema
      FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
     WHERE e.extname = 'pg_stat_statements';
    IF v_schema IS NULL THEN
        rank := 0;
        basis := 'not established';
        detail := 'pg_stat_statements is not installed in this database, so the statements that write WAL are not known';
        RETURN NEXT;
        RETURN;
    END IF;

    IF p_window IS NULL THEN
        BEGIN
            EXECUTE format('SELECT stats_reset FROM %I.pg_stat_statements_info', v_schema) INTO since;
        EXCEPTION WHEN others THEN
            since := NULL;
        END;
        BEGIN
            EXECUTE format('SELECT sum(s.wal_bytes) FROM %I.pg_stat_statements s WHERE s.toplevel', v_schema) INTO v_total;
        EXCEPTION WHEN others THEN
            rank := 0;
            basis := 'not established';
            detail := 'pg_stat_statements could not be read (' || SQLERRM || '); it must be preloaded';
            RETURN NEXT;
            RETURN;
        END;
        FOR r IN EXECUTE format(
            'SELECT d.datname::text AS database, a.rolname::text AS role, s.queryid, s.calls::numeric AS calls,
                    s.wal_bytes::numeric AS wal_bytes, s.wal_fpi::numeric AS wal_fpi,
                    s.wal_records::numeric AS wal_records, left(s.query, 200) AS query
               FROM %I.pg_stat_statements s
               LEFT JOIN pg_database d ON d.oid = s.dbid
               LEFT JOIN pg_roles a ON a.oid = s.userid
              WHERE s.wal_bytes > 0 AND s.toplevel
              ORDER BY s.wal_bytes DESC, s.queryid
              LIMIT %s', v_schema, p_limit)
        LOOP
            v_rank := v_rank + 1;
            rank := v_rank; basis := 'since reset';
            database := r.database; role := r.role; queryid := r.queryid; calls := r.calls;
            wal_bytes := r.wal_bytes; wal_fpi := r.wal_fpi; wal_records := r.wal_records;
            share := round(r.wal_bytes / nullif(v_total, 0), 3);
            until := now(); query := r.query;
            detail := 'cumulative since pg_stat_statements was reset; pass a window to see what wrote it recently';
            RETURN NEXT;
        END LOOP;
        RETURN;
    END IF;

    -- Between two samples: the latest and the earliest inside the window with the same
    -- pg_stat_statements reset. The sampler keeps the top 500 writers; a statement missing from the
    -- earlier sample is counted from the smallest value stored there when that sample was full, as a
    -- lower bound, and from zero when it was not.
    SELECT s.sampled_at, s.statements_reset INTO v_last
      FROM @extschema@.wal_pressure_snapshot s
     WHERE EXISTS (SELECT 1 FROM @extschema@.wal_pressure_statement t WHERE t.sampled_at = s.sampled_at)
     ORDER BY s.sampled_at DESC LIMIT 1;
    IF v_last.sampled_at IS NOT NULL THEN
        SELECT s.sampled_at INTO v_first_at
          FROM @extschema@.wal_pressure_snapshot s
         WHERE s.sampled_at >= v_last.sampled_at - p_window AND s.sampled_at < v_last.sampled_at
           AND s.statements_reset IS NOT DISTINCT FROM v_last.statements_reset
           AND EXISTS (SELECT 1 FROM @extschema@.wal_pressure_statement t WHERE t.sampled_at = s.sampled_at)
         ORDER BY s.sampled_at LIMIT 1;
    END IF;
    IF v_first_at IS NULL THEN
        rank := 0;
        basis := 'not established';
        detail := 'no two samples with statement counts inside the window; run wal_pressure_sample() regularly, or call wal_pressure_writers() without a window for the totals since reset';
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT min(t.wal_bytes), count(*) >= 500 INTO v_floor, v_full
      FROM @extschema@.wal_pressure_statement t WHERE t.sampled_at = v_first_at;

    FOR r IN
        WITH d AS (
            SELECT l.dbid, l.userid, l.queryid,
                   -- A counter lower than at the earlier sample means the entry was reset on its
                   -- own or evicted and came back: what it holds now was written since, a lower bound.
                   sum(CASE WHEN l.wal_bytes < f.wal_bytes OR l.calls < f.calls THEN l.calls
                            ELSE l.calls - coalesce(f.calls, 0) END) AS calls,
                   sum(CASE WHEN l.wal_bytes < f.wal_bytes OR l.calls < f.calls THEN l.wal_bytes
                            ELSE l.wal_bytes - coalesce(f.wal_bytes, CASE WHEN v_full THEN least(v_floor, l.wal_bytes) ELSE 0 END) END) AS wal_bytes,
                   sum(CASE WHEN l.wal_bytes < f.wal_bytes OR l.calls < f.calls THEN l.wal_fpi
                            ELSE l.wal_fpi - coalesce(f.wal_fpi, 0) END) AS wal_fpi,
                   sum(CASE WHEN l.wal_bytes < f.wal_bytes OR l.calls < f.calls THEN l.wal_records
                            ELSE l.wal_records - coalesce(f.wal_records, 0) END) AS wal_records,
                   bool_or((f.queryid IS NULL AND v_full) OR l.wal_bytes < f.wal_bytes OR l.calls < f.calls) AS lower_bound
              FROM @extschema@.wal_pressure_statement l
              LEFT JOIN @extschema@.wal_pressure_statement f
                ON f.sampled_at = v_first_at AND f.dbid = l.dbid AND f.userid = l.userid
               AND f.queryid = l.queryid AND f.toplevel = l.toplevel
             WHERE l.sampled_at = v_last.sampled_at AND l.toplevel
             GROUP BY l.dbid, l.userid, l.queryid
        )
        SELECT d.*, db.datname::text AS database, a.rolname::text AS role,
               sum(d.wal_bytes) OVER () AS total
          FROM d
          LEFT JOIN pg_database db ON db.oid = d.dbid
          LEFT JOIN pg_roles a ON a.oid = d.userid
         WHERE d.wal_bytes > 0
         ORDER BY d.wal_bytes DESC, d.queryid
         LIMIT p_limit
    LOOP
        v_rank := v_rank + 1;
        rank := v_rank; basis := 'between samples';
        database := r.database; role := r.role; queryid := r.queryid; calls := r.calls;
        wal_bytes := r.wal_bytes; wal_fpi := r.wal_fpi; wal_records := r.wal_records;
        share := round(r.wal_bytes / nullif(r.total, 0), 3);
        since := v_first_at; until := v_last.sampled_at;
        query := NULL;
        BEGIN
            EXECUTE format('SELECT left(s.query, 200) FROM %I.pg_stat_statements s
                             WHERE s.dbid = $1 AND s.userid = $2 AND s.queryid = $3 LIMIT 1', v_schema)
               INTO query USING r.dbid, r.userid, r.queryid;
        EXCEPTION WHEN others THEN
            query := NULL;
        END;
        detail := CASE WHEN r.lower_bound
                       THEN 'not among the top writers at the earlier sample, or its entry was reset or evicted since: the WAL is a lower bound'
                       ELSE 'the WAL written between the two samples' END;
        RETURN NEXT;
    END LOOP;
END
$fn$;

COMMENT ON FUNCTION @extschema@.wal_pressure_writers(interval, integer) IS
  'The statements that wrote the most WAL, from pg_stat_statements: since its reset (no window) or '
  'between the earliest and latest samples inside the window. Ids and counts are sampled; the query '
  'text is read live and is NULL once pg_stat_statements has evicted the entry.';

REVOKE ALL ON FUNCTION @extschema@.wal_pressure_generation(interval, interval) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.wal_pressure_writers(interval, integer) FROM PUBLIC;
