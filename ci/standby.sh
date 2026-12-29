#!/usr/bin/env bash
# ci/standby.sh <postgres major>: a bounded primary/delayed-standby fixture for standby not consuming.
set -euo pipefail
major=${1:?usage: ci/standby.sh <postgres major>}
bindir=$(pg_config --bindir)
if [ "$(id -u)" = 0 ]; then exec runuser -u postgres -- "$0" "$@"; fi
base=$(mktemp -d "/tmp/pg_wal_pressure-standby-${major}.XXXXXX")
primary="$base/primary"; standby="$base/standby"; sock="$base/socket"
mkdir -p "$sock"
pport=$((56000 + ${major%%[a-z]*} * 10)); sport=$((pport + 1))
started_primary=0; started_standby=0
cleanup() {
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
wal_level = replica
max_wal_senders = 5
CONF
"$bindir/pg_ctl" -D "$primary" -l "$primary.log" -w -t 60 start >/dev/null
started_primary=1
"${PSQL[@]}" -p "$pport" -d postgres -c 'CREATE EXTENSION pg_wal_pressure' >/dev/null || fail "pg_wal_pressure is not installed"
"$bindir/pg_basebackup" -h "$sock" -p "$pport" -U postgres -D "$standby" -X stream -R -c fast >/dev/null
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
for _ in $(seq 1 120); do
    lag=$("${PSQL[@]}" -p "$pport" -d postgres -Atc "SELECT count(*) FROM pg_stat_replication WHERE replay_lag > interval '0'" 2>/dev/null || true)
    [ "${lag:-0}" -gt 0 ] 2>/dev/null && break
    sleep 0.25
done
"${PSQL[@]}" -p "$pport" -d postgres -v ON_ERROR_STOP=1 -f test/replication/01_standby.sql
"${PSQL[@]}" -p "$pport" -d postgres -v ON_ERROR_STOP=1 -f test/replication/02_sample.sql \
    || fail "the sampler did not record the delayed standby, or it alerted"
"${PSQL[@]}" -p "$sport" -d postgres -v ON_ERROR_STOP=1 -f test/replication/03_standby_refuses.sql \
    || fail "the sampler or the alerts did not refuse on the standby"
echo "PASS  PG $major: standby not consuming is certain"
