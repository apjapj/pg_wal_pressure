# pg_wal_pressure changes

## 0.3.0 (2026-12-31)

A fix for false alarms on healthy replication, and why there is suddenly more WAL.
`ALTER EXTENSION pg_wal_pressure UPDATE TO '0.3.0'` applies both and keeps existing grants.

- **Fix: no finding for WAL in flight.** 0.2.0 reported every slot and standby with any gap at all,
  so a healthy streaming standby a few KB and milliseconds behind and an active logical slot holding
  a few hundred bytes were "certain" findings, and the daily check warned on healthy servers. Now an
  active slot is a finding only past `max_wal_size` (`wal_status` other than `reserved`, or retention
  of at least `max_wal_size`) or when its consumer has not replied for 30 seconds; an inactive slot is
  reported as before. A standby is a finding when WAL it was sent is unflushed and its flush lag is at
  least 10 seconds or it has not replied for 30 seconds. Replay delay alone (a
  delayed or paused standby) is no longer a `wal_pressure()` finding: it holds nothing on the primary,
  and the 0.2.0 alerts already used the flush side. A small gap that stops closing is still
  reported: the flush lag or the reply age keeps growing. The evidence says which rule fired.
  `ci/standby.sh` now proves a delayed standby and an active logical slot quiet under load, then
  freezes both consumers behind one small write and requires both findings
  (`test/replication/01_standby.sql`, `test/replication/04_stuck.sql`).
- **Why there is suddenly more WAL.** `wal_pressure_generation(window, baseline)` compares the WAL
  rate over the window with the median of the sampled intervals before it, with the full-page image
  share and checkpoints of each. `wal_pressure_writers(window, limit)` ranks the statements that
  wrote the most WAL, from `pg_stat_statements`, since its reset or between samples. The sampler
  stores `wal_records`, `wal_fpi`, `wal_fpi_bytes` (PostgreSQL 19 only) and the ids and WAL counts of
  the top 500 writers (new table `wal_pressure_statement`, no query text).

## 0.2.0 (2026-12-29)

Detect and Review. `ALTER EXTENSION pg_wal_pressure UPDATE TO '0.2.0'` adds everything below; the
0.1.0 rows and the healthy answer are unchanged.

- `wal_pressure_archive()`: the archiver in one row, even when nothing is piling up: the last
  archived file and its age, the last failure, whether it is current, and the files waiting to be
  archived with the oldest one's age. Without `pg_monitor` the waiting count is NULL and
  `not established`, never zero.
- `wal_pressure_checkpoints(interval)`: whether checkpoints are forced by WAL volume rather than
  timed, since the counters' reset and across a sampled window. A `CHECKPOINT` command counts as
  requested too, so the verdict compares the WAL written per requested checkpoint with
  `max_wal_size / (1 + checkpoint_completion_target)`. `forced by load` prints a doubled
  `max_wal_size` and its cost, and runs nothing.
- `wal_pressure_sample(timestamptz)`, `wal_pressure_prune(interval)` and `wal_pressure_trend(interval)`,
  with the `wal_pressure_snapshot` and `wal_pressure_history` tables: every slot and walsender at
  each sample, the counters and the archiver state. No client address, host, conninfo or query text.
  The sampler refuses on a standby.
- `wal_pressure_notify(interval)` and `wal_pressure_notify_resolved(interval)` on the `wal_pressure`
  channel, in the family alert format: a slot from 1 GiB retained and a standby from 30 seconds of
  flush lag, escalating at each doubling; a failing archive; checkpoints forced by load.
- Fix: the 0.1.0 readers put the extension's schema ahead of `pg_catalog` in their `search_path`; a
  function created in that schema under a catalog function's name would have run in its place. Every
  function now uses `pg_catalog, pg_temp`.
- The 0.1.0 full script moved to `previous/`; `scripts/check-upgrade.sh` proves an updated 0.1.0
  matches a fresh 0.2.0, tables and configuration tables included.
- Tests: `test/05_archive_checkpoints.sql`, `test/06_detect_review.sql` (real `NOTIFY` payloads), a
  forced-checkpoint fixture, and archive and standby fixture steps for the new functions. Seven new
  recorded defects; the 0.1.0 defect is re-pointed at the 0.2.0 script.

## 0.1.0 (2026-12-28)

The first public release.

- Skeleton only: control file, empty extension script, install and uninstall script pair, planned
  grants matrix, the no-`PUBLIC`/reader-grant test, lint, PGXN metadata, CI and the negative contract
  check.
- `wal_pressure()` and `wal_pressure_text()`, the slot-holding-WAL and
  standby-not-consuming findings, and the archive/checkpoint rows marked `not established` until
  their fixtures exist. The slot and standby fixtures are proved; no history or alert table.
- Fix: `archive failing` is reported only while the failure is current (nothing archived yet, or
  `last_failed_time` newer than `last_archived_time`) and clears on any later success, including a
  timeline history file. A recovered archive is no longer blamed from the history file name; the
  archive fixture proves it.
- Fix: a one-shot call no longer returns `WAL generation is high, no retention` or
  `checkpoint pressure` from cumulative counters. With no current finding and successful checkpoint
  and WAL prerequisite readings, `wal_pressure()` returns no rows and `wal_pressure_text()` returns
  `no finding`; a failed prerequisite reading returns a `not established` row and withholds the
  healthy answer. The slot sender match now uses the slot's `active_pid`, not the walsender's
  `application_name`.
- Fix: a failing archive is reported with `archive_mode = always` too, not only with `on`.
- `wal_pressure_command()` prints the drop and rebuild cost for an inactive slot; an
  active slot, a standby gap, a failing archive and a failed checkpoint or WAL prerequisite reading
  get no statement. The no-execution canary and grants test are included.
- Release checks: a stated inactive-slot benchmark with a self-check, a no-op upgrade
  fingerprint, an uninstall check and a defects suite.

Security contact: security@slonik.vip.
