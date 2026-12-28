# Installing pg_wal_pressure

**For: whoever installs it and whoever grants a reader access to it.**

## Requirements

| | |
|---|---|
| PostgreSQL | **14 or later.** |
| Preloaded libraries | None. Pure SQL, no restart. |
| Privileges to install | A superuser, for `CREATE EXTENSION` on the primary. |
| Reads | `pg_replication_slots`, `pg_stat_replication`, `pg_stat_archiver`, `pg_stat_wal`, `pg_stat_bgwriter` (14-16) or `pg_stat_checkpointer` (17+), `pg_settings`, WAL LSN functions. `pg_read_all_stats`/`pg_monitor` is optional. |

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

0.1.0 creates two readers and a command function. The command function prints a statement; it
never runs one.

| Object | Grant | Why | Without it |
|---|---|---|---|
| `CREATE EXTENSION` | superuser, primary only | installs the extension files and catalog rows | refused |
| `wal_pressure()`, `wal_pressure_text()` | `EXECUTE` to the reader role | the ranked causes and rendered text | refused |
| `wal_pressure_command()` | `EXECUTE` to the reader role | the least destructive proved statement and its cost; never run | refused |
| `pg_read_all_stats` / membership in `pg_monitor` | reader role, optional | other sessions | affected rows say `not established` |
| tables and write grants | none | v0.1 has no table, sampler or alert state and writes nothing | not applicable |

No extension-owned table or function may be readable or writable by `PUBLIC`. The grant test
creates a reader role, proves an explicit `EXECUTE` grant works, proves the default `PUBLIC` grant is
revoked, proves a role with no grant is refused, and proves nothing is `SECURITY DEFINER`. Everything
runs with the caller's rights. The tool never writes a table and never runs a statement.

## Uninstall

```sql
DROP EXTENSION pg_wal_pressure;
```

There is no history to lose.

## What it never does

It never runs a command, changes a setting, drops a slot, reads the archive command text, the server
log or the filesystem free space, or connects to another node. It prints advice; the operator decides.
