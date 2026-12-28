# pg_wal_pressure changes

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
