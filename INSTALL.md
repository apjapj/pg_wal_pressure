# Installing pg_wal_pressure

**For: whoever installs it and whoever grants a reader access to it.**

## Requirements

| | |
|---|---|
| PostgreSQL | **14 or later.** |
| Preloaded libraries | None. Pure SQL, no restart. |
| Privileges to install | A superuser, for `CREATE EXTENSION` on the primary. |
| Reads | `pg_replication_slots`, `pg_stat_replication`, `pg_stat_archiver`, `pg_stat_wal`, `pg_stat_bgwriter` (14-16) or `pg_stat_checkpointer` (17+), `pg_settings`, WAL LSN functions, and `pg_ls_archive_statusdir()` for the files waiting. `pg_read_all_stats`/`pg_monitor` is optional. |
| Writes | Only its own `wal_pressure_snapshot`, `wal_pressure_history`, `wal_pressure_statement` and `wal_pressure_alert` tables, and only from the sampler, the prune and the two alert functions. |

## Install

```bash
pgxn install pg_wal_pressure
```

Or from source:

```bash
git clone https://github.com/apjapj/pg_wal_pressure.git
cd pg_wal_pressure
sudo make install
```

On the **primary**:

```sql
CREATE EXTENSION pg_wal_pressure;
```

The primary is where WAL is generated, slots retain it and the archiver runs. A standby can run the
read-only receiver-side view, but the primary's slots and archive are not visible there.

## Alternative script pair

After `make install`, the same extension can be created or removed with:

```bash
psql -f scripts/sql/install.sql
psql -f scripts/sql/uninstall.sql
```

## Grants matrix

0.1.0 created two readers and a command function. The command function prints a statement; it
never runs one. 0.2.0 adds the archive and checkpoint readers, the sampler, the trend reader, the
prune and the alert pair. Everything runs with the caller's rights, so a function that calls another
extension function needs `EXECUTE` on both: `wal_pressure_checkpoints()` calls
`wal_pressure_checkpoint_counters()` and `wal_pressure_checkpoint_verdict(...)`; the sampler calls
`wal_pressure_archive()` and the counters helper; the alert pair calls `wal_pressure_checkpoints()`.

| Object | Grant | Why | Without it |
|---|---|---|---|
| `CREATE EXTENSION` | superuser, primary only | installs the extension files and catalog rows | refused |
| `wal_pressure()`, `wal_pressure_text()` | `EXECUTE` to the reader role | the ranked causes and rendered text | refused |
| `wal_pressure_command()` | `EXECUTE` to the reader role | the least destructive proved statement and its cost; never run | refused |
| `pg_read_all_stats` / membership in `pg_monitor` | reader role, optional | other sessions | affected rows say `not established`. From 0.3.0 the reply-age rule needs another role's walsender `reply_time`, which is hidden without it: an active slot whose consumer has frozen is then reported only once it passes `max_wal_size` or `wal_sender_timeout` makes it inactive |
| `wal_pressure_archive()` | `EXECUTE` to the reader role | the archiver's state, always one row | refused |
| `pg_ls_archive_statusdir()` (membership in `pg_monitor`) | reader and scheduling role, optional | count the files waiting | `ready_files` is NULL and `not established` |
| `wal_pressure_checkpoints(interval)` | `EXECUTE` on it and on `wal_pressure_checkpoint_counters()` and `wal_pressure_checkpoint_verdict(bigint, bigint, numeric, bigint, double precision, interval, text)`, plus `SELECT` on `wal_pressure_snapshot` for the sampled row | forced or timed checkpoints | refused; without the `SELECT` the sampled row is `not established` |
| `wal_pressure_sample(timestamptz)`, `wal_pressure_prune(interval)` | `EXECUTE`, the helpers above, and `SELECT, INSERT, DELETE` on `wal_pressure_snapshot` and `wal_pressure_history`, to the scheduling role on the primary | record and prune history | refused |
| `INSERT` on `wal_pressure_statement` for the scheduling role (0.3.0) | optional | sample the top WAL writers from `pg_stat_statements` | the sample records the gap; `wal_pressure_writers(window)` has no samples |
| `wal_pressure_generation(interval, interval)` (0.3.0) | `EXECUTE` and `SELECT` on `wal_pressure_snapshot` | WAL rate against the normal level | refused |
| `wal_pressure_writers(interval, integer)` (0.3.0) | `EXECUTE`, `SELECT` on `wal_pressure_snapshot` and `wal_pressure_statement`, and `pg_read_all_stats` to see other roles' statement text | the statements that wrote the most WAL (top-level statements) | refused; without `pg_read_all_stats` other roles' text is hidden by `pg_stat_statements`. `wal_pressure_statement` holds what the sampling role saw: a role with `SELECT` on it sees every sampled role, database, query id and WAL count, even without `pg_read_all_stats`. Grant it only to roles that may see that |
| `wal_pressure_trend(interval)` | `EXECUTE` and `SELECT` on the two history tables | how retained and unflushed WAL moved | refused |
| `wal_pressure_notify(interval)`, `wal_pressure_notify_resolved(interval)` | `EXECUTE`, the checkpoint reader and its helpers, `SELECT` on the history tables and `SELECT, INSERT, UPDATE, DELETE` on `wal_pressure_alert` | send and clear family alerts | refused |
| `pg_read_all_stats` for the scheduling role | optional | other roles' walsender LSNs and lag times in the history | the sample records the gap; standby alerts neither start nor clear from it |
| history tables | no grant from the extension | written only by the sampler, with the caller's rights | refused |

No extension-owned table or function may be readable or writable by `PUBLIC`. The grant test
creates a reader role, proves an explicit `EXECUTE` grant works, proves the default `PUBLIC` grant is
revoked, proves a role with no grant is refused, and proves nothing is `SECURITY DEFINER`. Everything
runs with the caller's rights. The readers write nothing and never run a statement; only the sampler,
the prune and the alert pair write, and only the extension's own tables.

The sampler and the alert pair refuse on a standby with an error: run the schedule on the primary.

## Uninstall

```sql
DROP EXTENSION pg_wal_pressure;
```

`DROP EXTENSION` removes the history and the standing alerts with it. `pg_dump` keeps the history
rows, because the snapshot and history tables are marked as configuration tables; standing alerts are
not dumped, so a restored database sends each current alert once more.

## Upgrade

```sql
ALTER EXTENSION pg_wal_pressure UPDATE TO '0.2.0';
```

The update adds the tables and functions, and changes the 0.1.0 readers' `search_path` to
`pg_catalog, pg_temp` with `ALTER FUNCTION`, which keeps their grants. `scripts/check-upgrade.sh`
proves that an updated 0.1.0 matches a fresh 0.2.0.

## What it never does

It never runs a command, changes a setting, drops a slot, reads the archive command text, the server
log or the filesystem free space, or connects to another node. It prints advice; the operator decides.
Its history never stores a client address, host, conninfo or query text.
