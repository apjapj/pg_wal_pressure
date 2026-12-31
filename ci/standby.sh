#!/usr/bin/env bash
# ci/standby.sh <postgres major>: a bounded primary/standby fixture for the slot and standby rules.
#
# Healthy first: a streaming standby on a physical slot that replays 30 seconds late on purpose
# (recovery_min_apply_delay) and an active logical slot with pg_recvlogical, under a light write load.
# Neither is a finding: the standby flushes promptly and the logical slot keeps only WAL in flight.
# Then broken: the standby's WAL receiver and pg_recvlogical are frozen (SIGSTOP) after one small
# write, so both keep a small gap that never closes; both must be reported once they have been
# silent for 30 seconds.
set -euo pipefail
major=${1:?usage: ci/standby.sh <postgres major>}
bindir=$(pg_config --bindir)
if [ "$(id -u)" = 0 ]; then exec runuser -u postgres -- "$0" "$@"; fi
base=$(mktemp -d "/tmp/pg_wal_pressure-standby-${major}.XXXXXX")
primary="$base/primary"; standby="$base/standby"; sock="$base/socket"
mkdir -p "$sock"
pport=$((56000 + ${major%%[a-z]*} * 10)); sport=$((pport + 1))
started_primary=0; started_standby=0; recv_pid=''; load_pid=''; frozen=''
cleanup() {
    [ -n "$frozen" ] && kill -CONT $frozen 2>/dev/null || true
    [ -n "$load_pid" ] && kill "$load_pid" 2>/dev/null || true
    [ -n "$recv_pid" ] && kill "$recv_pid" 2>/dev/null || true
    [ "$started_standby" = 1 ] && "$bindir/pg_ctl" -D "$standby" -m immediate -w -t 20 stop >/dev/null 2>&1 || true
    [ "$started_primary" = 1 ] && "$bindir/pg_ctl" -D "$primary" -m immediate -w -t 20 stop >/dev/null 2>&1 || true
    rm -rf "$base"
}
trap cleanup EXIT
fail() { echo "FAIL  PG $major: $1" >&2; exit 1; }
PSQL=("$bindir/psql" -X -q -v ON_ERROR_STOP=1 -U postgres -h "$sock")
"$bindir/initdb" -D "$primary" -A trust --no-locale >/dev/null
cat >> "$primary/postgresql.conf" <<CONF
port = $pport
listen_addresses = ''
unix_socket_directories = '$sock'
wal_level = logical
max_wal_senders = 5
max_replication_slots = 5
wal_sender_timeout = '5min'
CONF
"$bindir/pg_ctl" -D "$primary" -l "$primary.log" -w -t 60 start >/dev/null
started_primary=1
"${PSQL[@]}" -p "$pport" -d postgres -c 'CREATE EXTENSION pg_wal_pressure' >/dev/null || fail "pg_wal_pressure is not installed"
"${PSQL[@]}" -p "$pport" -d postgres -c "SELECT pg_create_physical_replication_slot('wal_pressure_s1')" >/dev/null
"$bindir/pg_basebackup" -h "$sock" -p "$pport" -U postgres -D "$standby" -X stream -R -S wal_pressure_s1 -c fast >/dev/null
cat >> "$standby/postgresql.conf" <<CONF
port = $sport
listen_addresses = ''
unix_socket_directories = '$sock'
hot_standby = on
recovery_min_apply_delay = '30s'
CONF
"$bindir/pg_ctl" -D "$standby" -l "$standby.log" -w -t 60 start >/dev/null
started_standby=1
for _ in $(seq 1 120); do
    [ "$("${PSQL[@]}" -p "$sport" -d postgres -Atc 'SELECT pg_is_in_recovery()' 2>/dev/null || true)" = t ] && break
    sleep 0.25
done
"${PSQL[@]}" -p "$pport" -d postgres -c 'CREATE TABLE wal_probe (id integer); INSERT INTO wal_probe VALUES (1)' >/dev/null
"$bindir/pg_recvlogical" -h "$sock" -p "$pport" -U postgres -d postgres -S wal_pressure_lg --create-slot -P test_decoding
"$bindir/pg_recvlogical" -h "$sock" -p "$pport" -U postgres -d postgres -S wal_pressure_lg --start -f /dev/null &
recv_pid=$!
( while "${PSQL[@]}" -p "$pport" -d postgres -c 'INSERT INTO wal_probe SELECT generate_series(1, 50)' >/dev/null 2>&1; do sleep 0.1; done ) &
load_pid=$!
for _ in $(seq 1 120); do
    lag=$("${PSQL[@]}" -p "$pport" -d postgres -Atc "SELECT count(*) FROM pg_stat_replication WHERE replay_lag > interval '1 second'" 2>/dev/null || true)
    [ "${lag:-0}" -gt 0 ] 2>/dev/null && break
    sleep 0.25
done
sleep 3
"${PSQL[@]}" -p "$pport" -d postgres -v ON_ERROR_STOP=1 -f test/replication/01_standby.sql \
    || fail "a healthy standby or an active logical slot was reported"
"${PSQL[@]}" -p "$pport" -d postgres -v ON_ERROR_STOP=1 -f test/replication/02_sample.sql \
    || fail "the sampler did not record the delayed standby, or it alerted"
kill "$load_pid"; wait "$load_pid" 2>/dev/null || true; load_pid=''
sleep 1
walrcv=$("${PSQL[@]}" -p "$sport" -d postgres -Atc 'SELECT pid FROM pg_stat_wal_receiver')
[ -n "$walrcv" ] || fail "the standby has no WAL receiver"
frozen="$walrcv $recv_pid"
kill -STOP $frozen
"${PSQL[@]}" -p "$pport" -d postgres -c 'INSERT INTO wal_probe VALUES (2)' >/dev/null
stuck=0
for _ in $(seq 1 30); do
    sleep 3
    if "${PSQL[@]}" -p "$pport" -d postgres -v ON_ERROR_STOP=1 -f test/replication/04_stuck.sql >/dev/null 2>&1; then
        stuck=1; break
    fi
done
"${PSQL[@]}" -p "$pport" -d postgres -v ON_ERROR_STOP=1 -f test/replication/04_stuck.sql \
    || fail "a frozen standby or logical consumer with a small gap was not reported within 90 seconds"
kill -CONT $frozen; frozen=''
"${PSQL[@]}" -p "$sport" -d postgres -v ON_ERROR_STOP=1 -f test/replication/03_standby_refuses.sql \
    || fail "the sampler or the alerts did not refuse on the standby"
echo "PASS  PG $major: healthy replication is quiet; a small gap that does not close is reported"
