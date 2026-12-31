-- 07_generation.sql: 0.3.0, why there is suddenly more WAL.
--
-- The verdicts need days of samples, so synthetic samples are written with fixed times and counters;
-- wal_pressure_generation() reads only the snapshot table. Then one live sample proves the sampler
-- fills the new counters and, with pg_stat_statements, the statement table; and the writers reader
-- ranks both since the reset and between synthetic samples. The extension tables are emptied before
-- and after.
CREATE EXTENSION IF NOT EXISTS pgtap;

SELECT plan(28);

DELETE FROM public.wal_pressure_alert;
DELETE FROM public.wal_pressure_snapshot;

CREATE FUNCTION pg_temp.snap(p_at timestamptz, p_bytes numeric, p_records numeric, p_fpi numeric,
                             p_cp bigint DEFAULT 0, p_reset timestamptz DEFAULT '2029-01-01 00:00+00',
                             p_fpi_bytes numeric DEFAULT NULL)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO public.wal_pressure_snapshot (sampled_at, wal_lsn, wal_bytes, wal_reset,
        checkpoints_timed, checkpoints_requested, checkpointer_reset, max_wal_size_bytes,
        checkpoint_completion_target, archive_mode, archive_failing, wal_records, wal_fpi, wal_fpi_bytes)
    VALUES (p_at, '0/0', p_bytes, p_reset, p_cp, 0, '2029-01-01 00:00+00', 1073741824, 0.9, 'off',
            false, p_records, p_fpi, p_fpi_bytes);
$$;

-- 1. No samples, then too few before the window.
SELECT is((SELECT verdict FROM public.wal_pressure_generation()), 'not established',
    'no samples: not established');
SELECT throws_ok($$SELECT * FROM public.wal_pressure_generation('2 hours', '1 hour')$$, '22023', NULL,
    'a window longer than the baseline is refused');
SELECT pg_temp.snap('2031-01-01 00:00+00', 0, 0, 0);
SELECT pg_temp.snap('2031-01-01 01:00+00', 3600000, 1000, 10);
SELECT pg_temp.snap('2031-01-01 02:00+00', 7200000, 2000, 20);
SELECT is((SELECT verdict FROM public.wal_pressure_generation()), 'not established',
    'one interval before the window is not a normal level');
SELECT ok((SELECT detail LIKE 'only 1 sampled intervals%' FROM public.wal_pressure_generation()),
    'the reason names the interval count');

-- 2. A steady day: 1000 bytes per second, 1% full-page images, one checkpoint an hour.
DELETE FROM public.wal_pressure_snapshot;
SELECT pg_temp.snap('2031-01-01 00:00+00'::timestamptz + make_interval(hours => h),
                    3600000::numeric * h, 10000::numeric * h, 100::numeric * h, h)
  FROM generate_series(0, 24) h;
SELECT is((SELECT verdict FROM public.wal_pressure_generation()), 'normal', 'a steady rate is normal');
SELECT is((SELECT baseline_bytes_per_second FROM public.wal_pressure_generation()), 1000.0,
    'the normal level is the median interval rate');
SELECT is((SELECT ratio FROM public.wal_pressure_generation()), 1.00, 'the window runs at the normal rate');
SELECT is((SELECT baseline_intervals FROM public.wal_pressure_generation()), 23::bigint,
    'every interval before the window counts');
SELECT is((SELECT window_fpi_byte_share FROM public.wal_pressure_generation()), NULL::numeric,
    'without wal_fpi_bytes (PostgreSQL 14 to 18) the byte share is NULL, not estimated');

-- 3. The last hour writes 5 times as much, a quarter of it full-page images, after 6 checkpoints.
SELECT pg_temp.snap('2031-01-02 01:00+00', 3600000::numeric * 24 + 18000000, 240000 + 20000, 2400 + 5000, 24 + 6);
SELECT is((SELECT verdict FROM public.wal_pressure_generation()), 'above normal',
    'five times the normal rate is above normal');
SELECT is((SELECT ratio FROM public.wal_pressure_generation()), 5.00, 'the ratio');
SELECT is((SELECT window_fpi_share FROM public.wal_pressure_generation()), 0.250,
    'the window''s full-page image share of records');
SELECT is((SELECT baseline_fpi_share FROM public.wal_pressure_generation()), 0.010,
    'the normal full-page image share');
SELECT is((SELECT window_checkpoints FROM public.wal_pressure_generation()), 6::bigint,
    'the checkpoints in the window');
SELECT ok((SELECT detail LIKE '%points at checkpoints (6 in the window, normally 1.00 per hour)%'
             FROM public.wal_pressure_generation()),
    'the detail ties the full-page images to the checkpoints');

-- 4. A counter reset inside the history drops that interval instead of reading a negative rate.
SELECT pg_temp.snap('2031-01-02 02:00+00', 1000, 10, 0, 31, '2031-01-02 01:30+00');
SELECT is((SELECT verdict FROM public.wal_pressure_generation()), 'not established',
    'the only window interval spans a reset, so the window has none');

-- 5. PostgreSQL 19 counts full-page image bytes; the byte share is then shown.
DELETE FROM public.wal_pressure_snapshot;
SELECT pg_temp.snap('2031-01-01 00:00+00'::timestamptz + make_interval(hours => h),
                    3600000::numeric * h, 10000::numeric * h, 100::numeric * h, h,
                    '2029-01-01 00:00+00', 360000::numeric * h)
  FROM generate_series(0, 8) h;
SELECT is((SELECT window_fpi_byte_share FROM public.wal_pressure_generation()), 0.100,
    'with wal_fpi_bytes the byte share is measured');

UPDATE public.wal_pressure_snapshot SET wal_fpi_bytes = NULL WHERE sampled_at = '2031-01-01 03:00+00';
SELECT is((SELECT baseline_fpi_byte_share FROM public.wal_pressure_generation()), 0.100,
    'intervals without wal_fpi_bytes (the first after an update) are left out of the byte share, not counted as zero');

-- 6. A live sample fills the new counters; the writers reader without pg_stat_statements.
DELETE FROM public.wal_pressure_snapshot;
SELECT sampled_at AS t07_at FROM public.wal_pressure_sample() \gset
SELECT ok((SELECT wal_records IS NOT NULL AND wal_fpi IS NOT NULL
             FROM public.wal_pressure_snapshot WHERE sampled_at = :'t07_at'),
    'the sampler records the WAL record and full-page image counters');
SELECT is((SELECT (wal_fpi_bytes IS NOT NULL) FROM public.wal_pressure_snapshot LIMIT 1),
          current_setting('server_version_num')::integer >= 190000,
    'wal_fpi_bytes is recorded exactly where the server has it');

-- 7. With pg_stat_statements: since the reset, then between two synthetic samples.
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
DELETE FROM public.wal_pressure_snapshot;
SELECT is((SELECT basis FROM public.wal_pressure_writers('1 hour')), 'not established',
    'a window with no statement samples is not established, not an error');
CREATE TABLE public.wal_pressure_t07 (id integer, v text);
INSERT INTO public.wal_pressure_t07 SELECT g, repeat('x', 200) FROM generate_series(1, 20000) g;
SELECT is((SELECT basis FROM public.wal_pressure_writers() WHERE rank = 1), 'since reset',
    'no window: ranked since the pg_stat_statements reset');
SELECT ok((SELECT query ILIKE '%wal_pressure_t07%' FROM public.wal_pressure_writers(NULL, 5)
            WHERE query ILIKE '%insert%wal_pressure_t07%' LIMIT 1),
    'the bulk insert is among the top WAL writers');

DELETE FROM public.wal_pressure_snapshot;
SELECT pg_temp.snap('2031-01-01 00:00+00', 0, 0, 0);
SELECT pg_temp.snap('2031-01-01 00:30+00', 0, 0, 0);
INSERT INTO public.wal_pressure_statement (sampled_at, dbid, userid, queryid, toplevel, calls, wal_records, wal_fpi, wal_bytes)
VALUES ('2031-01-01 00:00+00', 1, 10, 501, true, 10, 100, 1, 1000),
       ('2031-01-01 00:00+00', 1, 10, 502, true, 10, 100, 1, 900000),
       ('2031-01-01 00:30+00', 1, 10, 501, true, 50, 900, 90, 5001000),
       ('2031-01-01 00:30+00', 1, 10, 502, true, 11, 110, 1, 901000),
       ('2031-01-01 00:30+00', 1, 10, 503, true, 3, 30, 0, 30000),
       ('2031-01-01 00:00+00', 1, 10, 504, true, 90, 900, 9, 800000),
       ('2031-01-01 00:30+00', 1, 10, 504, true, 2, 20, 0, 2000);
SELECT is((SELECT queryid FROM public.wal_pressure_writers('1 hour') WHERE rank = 1), 501::bigint,
    'between samples, the statement that wrote the most in the window ranks first, not the biggest total');
SELECT is((SELECT wal_bytes FROM public.wal_pressure_writers('1 hour') WHERE queryid = 501), 5000000::numeric,
    'its WAL is the difference between the samples');
SELECT is((SELECT wal_bytes FROM public.wal_pressure_writers('1 hour') WHERE queryid = 503), 30000::numeric,
    'a statement new since the earlier (not full) sample counts from zero');

SELECT is((SELECT wal_bytes FROM public.wal_pressure_writers('1 hour') WHERE queryid = 504), 2000::numeric,
    'an entry reset on its own between the samples counts what it holds now');
SELECT ok((SELECT detail LIKE '%lower bound%' FROM public.wal_pressure_writers('1 hour') WHERE queryid = 504),
    'and is marked as a lower bound');
DROP TABLE public.wal_pressure_t07;
DELETE FROM public.wal_pressure_snapshot;
SELECT * FROM finish();
