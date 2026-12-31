# pg_wal_pressure alerts

pg_wal_pressure 0.2.0 sends family alerts on the `wal_pressure` channel, in the shared format described
in pg_incident_watch's `ALERTS.md`. A listener that already routes the other family tools on `tool`
and `subject` needs no new code.

## How it runs

Nothing is scheduled by the extension. A job on the **primary** runs, in order, every minute or so:

```sql
SELECT * FROM wal_pressure_sample();      -- record slots, walsenders, counters and the archiver now
SELECT wal_pressure_notify();             -- alerting for each new or doubled problem in that sample
SELECT wal_pressure_notify_resolved();    -- cleared for each problem that sample shows is over
```

and once a day:

```sql
SELECT * FROM wal_pressure_prune('30 days');
```

Both alert functions read the **latest sample**, never the live views, so an alert always describes
a sample that can be inspected afterwards in `wal_pressure_snapshot` and `wal_pressure_history`. On a
standby the sampler and both alert functions refuse with an error: a standby cannot see the primary's
slots or archive, and it cannot write.

## What alerts

| `alert` | Starts when, in the latest sample | Escalates | Subject | Clears when |
|---|---|---|---|---|
| `slot holding WAL` | a slot retains at least 1 GiB | each time the retained WAL is at least double the value at the last notification: 1, 2, 4, 8 GiB ... | `wal slot holding WAL <slot>` | the slot is gone, or retains less than 512 MiB |
| `standby not consuming` | a standby's flush lag is at least 30 seconds | each doubling: 30 s, 1 min, 2 min, 4 min ... | `wal standby not consuming <application_name>` | its flush lag is under 15 seconds, it has flushed everything it was sent, or it has no walsender |
| `archive failing` | the last archive attempt failed and nothing was archived since | binary | `wal archive failing` | a file is archived after the failure, or archiving is off |
| `checkpoints forced by load` | `wal_pressure_checkpoints()` calls the sampled window (default one hour) `forced by load` | binary | `wal checkpoints forced by load` | a later window is not forced by load |

The rungs are fixed product rules, not settings. Each is measured against the value at the **last
notification**, as the family contract requires, so a slot that grows a little every minute does not
page every minute. The clear thresholds are half the onset, so a value hovering at a rung does not
flap.

The standby rung is **flush** lag, not replay lag. A physical slot keeps WAL until the standby has
flushed it, so flush is what holds WAL on the primary. A standby that replays late on purpose
(`recovery_min_apply_delay`) flushes promptly and does not alert; `wal_pressure()` still shows its
replay gap. Several walsenders under one `application_name` are one subject, and the worst counts.

## What does not alert, and why

- **A slot under 1 GiB.** Every slot retains some WAL. `wal_pressure()` names it from the first byte.
- **A missing reading.** Without `pg_read_all_stats` the sampler cannot see another role's walsender
  lag times; the sample records the gap in `wal_pressure_snapshot.gaps`, and a standing standby alert
  is neither raised nor cleared from it.
- **A checkpoint window that is not established.** Fewer than two samples in the window, unreadable
  counters, or a counter reset between them. No onset, and a standing alert does not clear.
- **WAL generation as such.** There is still no rate threshold for "too much WAL"; forced checkpoints
  are the measured consequence that is reported.

## Payloads

`level` is the family's notification count: 1 at onset, then one more per escalation. `previous_level`
is null at onset and the replaced level at an escalation; it is absent on `cleared`, which carries the
last level reached. No query text, host, conninfo or client address is sent. Key set and order as
shipped; values illustrative.

```json
{"tool":"pg_wal_pressure","channel":"wal_pressure","event":"alerting","subject":"wal slot holding WAL reporting_replica",
 "sampled_at":"2026-12-28T14:02:00.418+00:00","level":2,"previous_level":1,"alert":"slot holding WAL",
 "object":"reporting_replica","retained_bytes":3221225472,"flush_lag_seconds":null,"slot_type":"physical",
 "active":false,"wal_status":"extended","ready_files":null,"last_failed_time":null,"last_archived_time":null,
 "checkpoints_requested":null,"checkpoints_timed":null,"sample_time":"2026-12-28T14:02:00+00:00"}
```

```json
{"tool":"pg_wal_pressure","channel":"wal_pressure","event":"cleared","subject":"wal slot holding WAL reporting_replica",
 "sampled_at":"2026-12-28T15:10:01.902+00:00","level":2,"alert":"slot holding WAL","object":"reporting_replica",
 "peak_value":3758096384,"first_seen":"2026-12-28T13:40:00.311+00:00",
 "reason":"the slot is gone","sample_time":"2026-12-28T15:10:00+00:00"}
```

`sampled_at` is the `NOTIFY` time, as the family contract defines it. `sample_time` is this tool's own
key: the sample the alert was read from. `retained_bytes` is set on slot alerts, `flush_lag_seconds`
on standby alerts, `ready_files`, `last_failed_time` and `last_archived_time` on archive alerts, and
the two checkpoint counts on checkpoint alerts; the others are null. `peak_value` on `cleared` is the
highest value seen: bytes for a slot, seconds for a standby, null for the binary alerts.

## Retention

`wal_pressure_prune(interval)` deletes samples older than the interval; the default keeps 30 days.
A sample is one header row plus one row per slot and walsender, so sampling every minute with three
standbys, each with a slot, is about 10,000 rows a day. Keep more history than the checkpoint window you alert on.
