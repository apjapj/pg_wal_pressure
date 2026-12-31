#!/usr/bin/env bash
# vendored from the extension template at aef055d86ed9; do not edit here.
# Edit the template and re-run its sync.sh for this repository.
# template-sha256: 01bdcb0241c7dccc506a662f55bbbe603af5f559cfd4510cad64aec594aedea7
# ci/in-container.sh: run the matrix inside a pg-test container, with no Docker and no image pull.
set -euo pipefail
cd "$(dirname "$0")/.."

export PGUSER=${PGUSER:-postgres}
export PGDATABASE=${PGDATABASE:-postgres}
export PATH="$(pg_config --bindir):$PATH"

base=$(mktemp -d /tmp/pg_wal_pressure-incontainer.XXXXXX)
chown postgres:postgres "$base"
mkdir "$base/socket"; chown postgres:postgres "$base/socket"
runuser -u postgres -- initdb -D "$base/data" -A trust --no-locale >/tmp/pg_wal_pressure-initdb.log 2>&1
export PGDATA="$base/data" PGHOST="$base/socket" PGPORT=55432
runuser -u postgres -- pg_ctl -D "$PGDATA" -l "$base/server.log" \
    -o "-c listen_addresses='' -c port=$PGPORT -c unix_socket_directories=$PGHOST -c shared_preload_libraries=pg_stat_statements" \
    -w -t 60 start >/tmp/pg_wal_pressure-start.log 2>&1 || {
    echo "ci/in-container.sh: could not start a private PostgreSQL cluster" >&2
    cat /tmp/pg_wal_pressure-start.log >&2; cat "$base/server.log" >&2 2>/dev/null || true; exit 1
}
psql -X -v ON_ERROR_STOP=1 -c 'SELECT 1' >/dev/null

make install >/dev/null
psql -X -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements" >/dev/null
if [ -f ci/repo-hooks.sh ]; then PGREG_MODE=container PGREG_EXT=pg_wal_pressure ./ci/repo-hooks.sh setup || exit 1; fi
psql -X -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS pg_wal_pressure" >/dev/null
psql -X -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS pgtap" >/dev/null
want=$(sed -n "s/^default_version *= *'\([^']*\)'/\1/p" pg_wal_pressure.control)
got=$(psql -X -tAc "SELECT extversion FROM pg_extension WHERE extname = 'pg_wal_pressure'")
echo "control says ${want}, server loaded ${got}"
[ -n "$want" ] && [ "$got" = "$want" ] || { echo "the loaded version is not this checkout" >&2; exit 1; }

fail=0
for f in test/*.sql; do
    set +e; out=$(psql -X -v ON_ERROR_STOP=1 -f "$f" 2>&1); rc=$?; set -e
    printf '%s\n' "$out"
    [ "$rc" -eq 0 ] || fail=1
    case "$out" in
        *"not ok"*|*"Looks like you planned"*|*"Bad plan"*) fail=1 ;;
    esac
done
psql -X -v ON_ERROR_STOP=1 -c 'BEGIN; SELECT 1/0; ROLLBACK;' >/dev/null 2>&1 && {
    echo "the harness accepted a file that died before its plan" >&2; fail=1; }

if [ -f scenarios/run.sh ]; then ./scenarios/run.sh || fail=1; fi

# Recorded defects: each defects/<id>.patch puts one fixed bug back, and scripts/check-defects.sh
# requires the test named in its .meta to fail again. By default it runs once, on the newest major
# (DEFECTS_MAJOR, default 19), because most defects are a property of the SQL and repeating them on
# every major multiplies the runner time. A repository whose defects depend on the major lists the
# majors to run in defects/majors (space or newline separated, `#` comments), for example "17 19".
major=$(pg_config --version | sed -n 's/^PostgreSQL \([0-9][0-9]*\).*/\1/p')
if ls defects/*.patch >/dev/null 2>&1; then
    want_majors=${DEFECTS_MAJOR:-19}
    if [ -f defects/majors ]; then
        want_majors=$(sed 's/#.*//' defects/majors | tr -s ' \t\n' ' '); want_majors=$(echo $want_majors)
        case "$want_majors" in
            *[!0-9\ ]*|'') echo "defects/majors must list major numbers only: '$want_majors'" >&2; fail=1 ;;
        esac
    fi
    run_here=0
    for m in $want_majors; do [ "$m" = "$major" ] && run_here=1; done
    if [ ! -x scripts/check-defects.sh ]; then
        echo "defects/ holds patches but scripts/check-defects.sh is missing or not executable" >&2
        fail=1
    elif [ "$run_here" -eq 1 ]; then
        # Without patch(1) every defect reports "the patch does not apply", which reads like a
        # stale patch; name the real cause instead.
        if command -v patch >/dev/null 2>&1; then
            ./scripts/check-defects.sh --local || fail=1
        else
            echo "defects: patch(1) is not installed in this image" >&2; fail=1
        fi
    else
        echo "defects: run on PostgreSQL $want_majors only; this is $major"
    fi
fi
if [ -f ci/repo-hooks.sh ]; then PGREG_MODE=container PGREG_EXT=pg_wal_pressure ./ci/repo-hooks.sh checks || fail=1; fi

# Planted binding: plant operators and functions in the install schema, install and update, and fail
# if anything the extension created depends on a plant (ci/check-planted-binding.sh). It takes
# seconds (pg_lock_tree install and update: 5 s on PG 19), so it runs on every major; PLANT_MAJORS
# narrows it.
for m in ${PLANT_MAJORS:-$major}; do
    if [ "$m" = "$major" ] && [ -x ci/check-planted-binding.sh ]; then ./ci/check-planted-binding.sh || fail=1; fi
done

psql -X -v ON_ERROR_STOP=1 -c "DROP EXTENSION pg_wal_pressure" >/dev/null
left=$(psql -X -tAc "SELECT count(*) FROM pg_extension WHERE extname = 'pg_wal_pressure'")
[ "$left" = "0" ] || { echo "the extension survived DROP EXTENSION" >&2; fail=1; }

if [ -f scripts/sql/install.sql ] && [ -f scripts/sql/uninstall.sql ]; then
    psql -X -v ON_ERROR_STOP=1 -f scripts/sql/install.sql >/dev/null
    got=$(psql -X -tAc "SELECT extversion FROM pg_extension WHERE extname = 'pg_wal_pressure'")
    [ "$got" = "$want" ] || { echo "the install script did not create $want" >&2; fail=1; }
    psql -X -v ON_ERROR_STOP=1 -f scripts/sql/uninstall.sql >/dev/null
    left=$(psql -X -tAc "SELECT count(*) FROM pg_extension WHERE extname = 'pg_wal_pressure'")
    [ "$left" = "0" ] || { echo "the uninstall script left the extension installed" >&2; fail=1; }
fi
exit "$fail"
