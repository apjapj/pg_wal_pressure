#!/usr/bin/env bash
# ci/checkpoints.sh <postgres major>: a bounded forced-checkpoint fixture. A scratch cluster with a
# 32 MB max_wal_size and a one-hour checkpoint_timeout writes about 160 MB of WAL, so PostgreSQL
# requests checkpoints because of WAL volume; then, after a counter reset, CHECKPOINT commands
# request checkpoints with almost no WAL behind them. The reader must call the first forced by load
# and the second not, on both bases, and the alert must start and clear once.
set -euo pipefail
major=${1:?usage: ci/checkpoints.sh <postgres major>}
bindir=$(pg_config --bindir)
if [ "$(id -u)" = 0 ]; then exec runuser -u postgres -- "$0" "$@"; fi
base=$(mktemp -d "/tmp/pg_wal_pressure-checkpoints-${major}.XXXXXX")
data="$base/data"; sock="$base/socket"
mkdir -p "$sock"
port=$((58000 + ${major%%[a-z]*} * 10))
started=0
cleanup() {
    [ "$started" = 1 ] && "$bindir/pg_ctl" -D "$data" -m immediate -w -t 20 stop >/dev/null 2>&1 || true
    rm -rf "$base"
}
trap cleanup EXIT
fail() { echo "FAIL  PG $major: $1" >&2; exit 1; }
PSQL=("$bindir/psql" -X -q -v ON_ERROR_STOP=1 -U postgres -h "$sock" -p "$port" -d postgres)
q() { "${PSQL[@]}" -Atc "$1"; }
reset_counters() {
    q "DO \$\$ BEGIN BEGIN PERFORM pg_stat_reset_shared('checkpointer'); EXCEPTION WHEN others THEN PERFORM pg_stat_reset_shared('bgwriter'); END; PERFORM pg_stat_reset_shared('wal'); END \$\$" >/dev/null
}
wait_requested() { # minimum
    for _ in $(seq 1 240); do
        [ "$(q "SELECT requested >= $1 FROM wal_pressure_checkpoint_counters()")" = t ] && return 0
        sleep 0.25
    done
    fail "fewer than $1 requested checkpoints were counted"
}
"$bindir/initdb" -D "$data" -A trust --no-locale >/dev/null
cat >> "$data/postgresql.conf" <<CONF
port = $port
listen_addresses = ''
unix_socket_directories = '$sock'
max_wal_size = '32MB'
min_wal_size = '32MB'
checkpoint_timeout = '1h'
CONF
"$bindir/pg_ctl" -D "$data" -l "$data.log" -w -t 60 start >/dev/null
started=1
"${PSQL[@]}" -c 'CREATE EXTENSION pg_wal_pressure' >/dev/null || fail "pg_wal_pressure is not installed"

# 1. WAL volume. The samples are a second apart so they are distinct.
reset_counters
sleep 1
q "SELECT * FROM wal_pressure_sample()" >/dev/null
q "CREATE TABLE wal_probe AS SELECT g, repeat('x', 500) AS pad FROM generate_series(1, 250000) g" >/dev/null
wait_requested 3
sleep 1
q "SELECT * FROM wal_pressure_sample()" >/dev/null
"${PSQL[@]}" -f test/checkpoints/01_forced.sql || fail "checkpoints forced by WAL volume are not called forced by load"

# 2. CHECKPOINT commands after a reset, with a sample on each side of them.
reset_counters
sleep 1
q "SELECT * FROM wal_pressure_sample()" >/dev/null
for _ in 1 2 3 4; do
    q "INSERT INTO wal_probe VALUES (0, 'y')" >/dev/null
    q "CHECKPOINT" >/dev/null
done
wait_requested 4
sleep 1
q "SELECT * FROM wal_pressure_sample()" >/dev/null
"${PSQL[@]}" -f test/checkpoints/02_commands.sql || fail "CHECKPOINT commands are called forced by load"
echo "PASS  PG $major: forced checkpoints are told from CHECKPOINT commands"
