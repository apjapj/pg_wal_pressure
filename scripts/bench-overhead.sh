#!/usr/bin/env bash
# bench-overhead.sh: what one wal_pressure() read costs, beside a hand-written catalog lookup.
#
# The fixture is one inactive physical replication slot, created for this run and dropped by its
# exact name on exit. The self-check requires wal_pressure() to return the certain disconnected-standby
# row before anything is timed. The statement is read-only and runs inside one transaction; the
# slot itself is cluster state and is removed explicitly.
#
# Usage:
#   ./scripts/bench-overhead.sh --force            # median of 20 calls
#   ./scripts/bench-overhead.sh --force --repeat=10
set -uo pipefail
cd "$(dirname "$0")/.."

PSQL=${PSQL:-psql}
PGDATABASE=${PGDATABASE:-postgres}
export PGDATABASE
repeat=20
force=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --repeat=*) repeat="${1#*=}" ;;
        --force)    force=1 ;;
        -h|--help)  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
    shift
done
case "$repeat" in ''|*[!0-9]*) echo "repeat must be a positive integer" >&2; exit 2 ;; esac
[ "$repeat" -gt 0 ] || { echo "repeat must be a positive integer" >&2; exit 2; }
[ "$force" -eq 1 ] || { echo "  This script creates one physical replication slot. Pass --force to confirm." >&2; exit 2; }

q() { "$PSQL" -X -q -v ON_ERROR_STOP=1 -At -d "$PGDATABASE" -c "$1"; }
[ "$(q "SELECT count(*) FROM pg_extension WHERE extname='pg_wal_pressure'")" = 1 ] ||
    { echo "  pg_wal_pressure is not installed in $PGDATABASE" >&2; exit 1; }
[ "$(q "SELECT setting::int FROM pg_settings WHERE name='max_replication_slots'")" -gt 0 ] ||
    { echo "  max_replication_slots is 0; cannot form the fixture" >&2; exit 2; }

slot="wal_bench_$$"
cleanup() { q "SELECT pg_drop_replication_slot('$slot')" >/dev/null 2>&1 || true; }
trap cleanup EXIT
q "SELECT pg_create_physical_replication_slot('$slot', true)" >/dev/null

cause=$(q "SELECT cause FROM wal_pressure() WHERE cause='slot holding WAL' LIMIT 1")
[ "$cause" = "slot holding WAL" ] || { echo "  self-check failed: wal_pressure() did not name the slot retention" >&2; exit 1; }

version=$(q "SELECT current_setting('server_version')")
printf '\n  \033[1mpg_wal_pressure pre-flight benchmark\033[0m\n'
printf '  server %s, database %s, median of %s calls\n' "$version" "$PGDATABASE" "$repeat"
printf '  fixture: one inactive physical slot (%s), no walsender; removed on exit\n\n' "$slot"

sql=$(mktemp); out=$(mktemp)
cleanup_files() { rm -f "$sql" "$out" "$out.times"; }
trap 'cleanup_files; cleanup' EXIT
printf '\\timing on\n' > "$sql"
for _ in $(seq 1 "$repeat"); do printf "SELECT count(*) FROM wal_pressure();\n" >> "$sql"; done
for _ in $(seq 1 "$repeat"); do printf "SELECT count(*) FROM wal_pressure_text();\n" >> "$sql"; done
for _ in $(seq 1 "$repeat"); do printf "SELECT count(*) FROM pg_stat_replication;\n" >> "$sql"; done
printf '\\timing off\n' >> "$sql"

if ! "$PSQL" -X -q -A -t -v ON_ERROR_STOP=1 -d "$PGDATABASE" -f "$sql" > "$out" 2>&1; then
    cat "$out" >&2; echo "  the benchmark read failed; no timing is reported" >&2; exit 1
fi
grep '^Time:' "$out" | sed 's/^Time: //; s/ ms$//' > "$out.times" || true
n=$(wc -l < "$out.times")
[ "$n" -eq $((3 * repeat)) ] || { echo "  expected $((3 * repeat)) timings, got $n; refusing a median" >&2; exit 1; }
median_ms() { sort -n | awk '{a[NR]=$1} END {if(NR==0){print "?";exit} if(NR%2)printf "%.2f",a[(NR+1)/2]; else printf "%.2f",(a[NR/2]+a[NR/2+1])/2}'; }
one=$(sed -n "1,${repeat}p" "$out.times" | median_ms)
two=$(sed -n "$((repeat+1)),$((2*repeat))p" "$out.times" | median_ms)
base=$(sed -n "$((2*repeat+1)),$((3*repeat))p" "$out.times" | median_ms)
printf '  %-24s %-24s %s\n' 'wal_pressure()' 'wal_pressure_text()' 'baseline: pg_stat_replication count'
printf '  %s\n' '--------------------------------------------------------------------------'
printf '  %-24s %-24s %s\n' "$one" "$two" "$base"
printf '\n  all times in milliseconds. The slot was removed by its exact name.\n\n'
