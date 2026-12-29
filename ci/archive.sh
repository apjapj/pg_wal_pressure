#!/usr/bin/env bash
# ci/archive.sh <postgres major>: a bounded failing-then-recovered archive fixture, including a
# timeline history file whose newer success clears the last failure under the timestamp rule. The
# first failure and recovery also check the 0.2.0 archive state, sampler and alert pair.
set -euo pipefail
major=${1:?usage: ci/archive.sh <postgres major>}
bindir=$(pg_config --bindir)
if [ "$(id -u)" = 0 ]; then exec runuser -u postgres -- "$0" "$@"; fi
base=$(mktemp -d "/tmp/pg_wal_pressure-archive-${major}.XXXXXX")
data="$base/data"; sock="$base/socket"; hold="$base/hold"
mkdir -p "$sock"
port=$((57000 + ${major%%[a-z]*} * 10))
started=0
cleanup() {
    rm -f "$hold"
    [ "$started" = 1 ] && "$bindir/pg_ctl" -D "$data" -m immediate -w -t 20 stop >/dev/null 2>&1 || true
    rm -rf "$base"
}
trap cleanup EXIT
fail() { echo "FAIL  PG $major: $1" >&2; exit 1; }
PSQL=("$bindir/psql" -X -q -v ON_ERROR_STOP=1 -U postgres -h "$sock" -p "$port" -d postgres)
q() { "${PSQL[@]}" -Atc "$1"; }
wait_for() { # condition description
    for _ in $(seq 1 360); do
        [ "$(q "$1")" = t ] && return 0
        sleep 0.25
    done
    fail "$2"
}
set_command() {
    q "ALTER SYSTEM SET archive_command = '${1//\'/\'\'}'" >/dev/null
    q "SELECT pg_reload_conf()" >/dev/null
    sleep 1
}
next_segment() {
    q "CREATE TABLE IF NOT EXISTS wal_probe (id integer); INSERT INTO wal_probe VALUES (1)" >/dev/null
    q "SELECT pg_switch_wal()" >/dev/null
}
"$bindir/initdb" -D "$data" -A trust --no-locale >/dev/null
cat >> "$data/postgresql.conf" <<CONF
port = $port
listen_addresses = ''
unix_socket_directories = '$sock'
wal_level = replica
archive_mode = on
archive_command = 'false'
CONF
"$bindir/pg_ctl" -D "$data" -l "$data.log" -w -t 60 start >/dev/null
started=1
"${PSQL[@]}" -c 'CREATE EXTENSION pg_wal_pressure' >/dev/null || fail "pg_wal_pressure is not installed"

next_segment
wait_for "SELECT failed_count > 0 FROM pg_stat_archiver" "no archive attempt failed"
"${PSQL[@]}" -f test/archive/01_failing.sql || fail "a failure with nothing archived is not reported"
"${PSQL[@]}" -f test/archive/04_failing_state.sql || fail "the 0.2.0 archive state does not show the failure"
"${PSQL[@]}" -f test/archive/06_alert_onset.sql || fail "the failing archive did not alert once"

set_command 'true'
next_segment
wait_for "SELECT coalesce(last_archived_time > last_failed_time, false)
            AND NOT EXISTS (SELECT 1 FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready')
          FROM pg_stat_archiver" "the archive did not recover"
"${PSQL[@]}" -f test/archive/02_recovered.sql || fail "a recovered archive is still reported"
"${PSQL[@]}" -f test/archive/05_recovered_state.sql || fail "the 0.2.0 archive state is wrong after recovery"
"${PSQL[@]}" -f test/archive/07_alert_cleared.sql || fail "the recovered archive did not clear once"

failed=$(q "SELECT failed_count FROM pg_stat_archiver")
set_command 'false'
next_segment
# The archiver tries one file three times before it looks for another, so wait for all three.
wait_for "SELECT failed_count >= $failed + 3 AND last_failed_time > last_archived_time FROM pg_stat_archiver" \
    "the second failure did not happen"
"${PSQL[@]}" -f test/archive/01_failing.sql || fail "a failure after a success is not reported"

# A history file goes first. Hold the segment's next attempt open, so that the history success is the
# newest archiver event; under the current-state rule that clears the last failure.
touch "$hold"
printf '1\t0/0\tfixture\n' > "$data/pg_wal/00000009.history"
touch "$data/pg_wal/archive_status/00000009.history.ready"
set_command "case %f in *.history) true;; *) while [ -f $hold ]; do sleep 0.2; done; false;; esac"
next_segment # wakes the archiver
wait_for "SELECT coalesce(last_archived_wal = '00000009.history' AND last_archived_time > last_failed_time, false)
          FROM pg_stat_archiver" "the history file was not archived ahead of the segment"
"${PSQL[@]}" -f test/archive/03_history_recovered.sql || fail "a newer history success did not clear the last failure"

set_command 'true'
rm -f "$hold"
wait_for "SELECT last_archived_wal NOT LIKE '%.history'
            AND NOT EXISTS (SELECT 1 FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready')
          FROM pg_stat_archiver" "the archive did not recover after the history case"
"${PSQL[@]}" -f test/archive/02_recovered.sql || fail "the report stayed after the history case"

# archive_mode = always archives on the primary too. It only takes effect at a restart.
q "ALTER SYSTEM SET archive_mode = 'always'" >/dev/null
set_command 'false'
"$bindir/pg_ctl" -D "$data" -l "$data.log" -m fast -w -t 60 restart >/dev/null
[ "$(q "SHOW archive_mode")" = always ] || fail "archive_mode did not become always"
failed=$(q "SELECT failed_count FROM pg_stat_archiver")
next_segment
wait_for "SELECT failed_count > $failed AND last_failed_time > coalesce(last_archived_time, '-infinity')
          FROM pg_stat_archiver" "no failure with archive_mode = always"
"${PSQL[@]}" -f test/archive/01_failing.sql || fail "a failure with archive_mode = always is not reported"
set_command 'true'
next_segment
wait_for "SELECT coalesce(last_archived_time > last_failed_time, false)
            AND NOT EXISTS (SELECT 1 FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready')
          FROM pg_stat_archiver" "the archive did not recover with archive_mode = always"
"${PSQL[@]}" -f test/archive/02_recovered.sql || fail "a recovered archive is still reported with archive_mode = always"
echo "PASS  PG $major: archive failing is reported only while current"
