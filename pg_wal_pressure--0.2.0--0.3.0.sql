-- pg_wal_pressure 0.2.0 to 0.3.0: no finding for WAL in flight, and why there is suddenly more WAL.
\echo Use "ALTER EXTENSION pg_wal_pressure UPDATE TO '0.3.0'" to load this file. \quit

-- Fix: 0.2.0 reported every slot and standby with any gap at all, so a healthy streaming standby a
-- few KB and milliseconds behind, and an active logical slot holding a few hundred bytes, were
-- "certain" findings. 0.3.0 reports an active slot only past max_wal_size or when its consumer has
-- not replied for 30 seconds, an inactive slot as before, and a standby when its flush lag is at
-- least 10 seconds, or it has not replied for 30 seconds with WAL unflushed.
-- The function keeps its signature, so its grants stay.
CREATE OR REPLACE FUNCTION @extschema@.wal_pressure()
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


-- The sampler also records the WAL record and full-page image counters, and the top WAL writers in
-- pg_stat_statements. New columns go at the end, as in a fresh install.
ALTER TABLE @extschema@.wal_pressure_snapshot
    ADD COLUMN wal_records numeric,
    ADD COLUMN wal_fpi numeric,
    ADD COLUMN wal_fpi_bytes numeric,
    ADD COLUMN statements_reset timestamptz;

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

CREATE OR REPLACE FUNCTION @extschema@.wal_pressure_sample(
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

