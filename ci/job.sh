#!/usr/bin/env bash
# vendored from the extension template at f8692d148fee; do not edit here.
# Edit the template and re-run its sync.sh for this repository.
# template-sha256: 5f669c81556f8486cc096065b80ccad5442c4935d7f6a94993aeb8d6ccc2a827
# ci/job.sh <postgres major> [apt major]: the Docker matrix job. Build a scratch server, copy the
# release files, install the extension, run the tests and scenarios, then install/uninstall.
#
# The container is named for this run and this process; it is removed by that exact name. The script
# never lists all containers and never prunes.
set -euo pipefail
v=${1:?usage: ci/job.sh <postgres major> [apt major]}
apt=${2:-$v}; apt=${apt%%rc*}; apt=${apt%%beta*}
cd "$(dirname "$0")/.."

if ! command -v docker >/dev/null 2>&1; then
    echo "ci/job.sh: the docker CLI is not on PATH" >&2; exit 1
fi
if ! docker info >/dev/null 2>&1; then
    echo "ci/job.sh: the docker daemon is not answering; this job needs it" >&2; exit 1
fi

image=pg_wal_pressure-ci:$v
c="pg_wal_pressure-ci-$v-$$"
fail=0
docker build -q --build-arg PG_MAJOR="$v" --build-arg APT_MAJOR="$apt" -t "$image" ci/ >/dev/null || exit 1
docker rm -f -v "$c" >/dev/null 2>&1 || true
docker run -d --rm --name "$c" --label owner=pg_wal_pressure -e POSTGRES_PASSWORD=test "$image" >/dev/null || exit 1
trap 'docker rm -f -v "$c" >/dev/null 2>&1' EXIT
for _ in $(seq 1 90); do
    docker exec "$c" pg_isready -U postgres -q && break
    sleep 2
done
sleep 2

# The test suite reads the live pg_stat_statements view. Preload it once; the library is harmless
# to a repository that does not use it.
docker exec "$c" psql -X -U postgres -v ON_ERROR_STOP=1 \
    -c "ALTER SYSTEM SET shared_preload_libraries = 'pg_stat_statements'" >/dev/null
docker restart "$c" >/dev/null
for _ in $(seq 1 90); do
    docker exec -u postgres "$c" psql -X -tAc 'SELECT 1' >/dev/null 2>&1 && break
    sleep 2
done

run_sql_file() { docker exec "$c" psql -X -U postgres -v ON_ERROR_STOP=1 -f "$1"; }

want=$(sed -n "s/^default_version *= *'\([^']*\)'/\1/p" pg_wal_pressure.control)
[ -n "$want" ] || { echo "the control file has no default_version" >&2; exit 1; }
sharedir=$(docker exec "$c" pg_config --sharedir)
docker cp pg_wal_pressure.control "$c:$sharedir/extension/pg_wal_pressure.control" >/dev/null
docker cp "pg_wal_pressure--${want}.sql" "$c:$sharedir/extension/pg_wal_pressure--${want}.sql" >/dev/null

if [ -f ci/repo-hooks.sh ]; then
    PGREG_MODE=host PGREG_CONTAINER="$c" PGREG_EXT=pg_wal_pressure ./ci/repo-hooks.sh setup || exit 1
fi

docker exec "$c" psql -X -U postgres -v ON_ERROR_STOP=1 -c "CREATE EXTENSION pg_wal_pressure" >/dev/null
docker exec "$c" psql -X -U postgres -v ON_ERROR_STOP=1 -c "CREATE EXTENSION pgtap" >/dev/null
got=$(docker exec "$c" psql -X -U postgres -tAc "SELECT extversion FROM pg_extension WHERE extname = 'pg_wal_pressure'")
echo "control says ${want}, server loaded ${got}"
[ -n "$want" ] && [ "$got" = "$want" ] || { echo "the loaded version is not this checkout" >&2; exit 1; }

docker cp test "$c:/tmp/pg_wal_pressure-test" >/dev/null
for f in test/*.sql; do
    base=$(basename "$f")
    set +e
    out=$(run_sql_file "/tmp/pg_wal_pressure-test/$base" 2>&1)
    rc=$?
    set -e
    printf '%s\n' "$out"
    [ "$rc" -eq 0 ] || { echo "the test file $base exited non-zero" >&2; fail=1; }
    case "$out" in
        *"not ok"*|*"Looks like you planned"*|*"Bad plan"*) fail=1 ;;
    esac
done

# A file that dies before its plan must fail the job, not pass because no assertion said "not ok".
docker exec "$c" sh -c 'printf "BEGIN; SELECT 1/0; ROLLBACK;\n" > /tmp/pg_wal_pressure-broken.sql'
set +e; run_sql_file /tmp/pg_wal_pressure-broken.sql >/dev/null 2>&1; broken_rc=$?; set -e
[ "$broken_rc" -ne 0 ] || { echo "the harness accepted a file that died before its plan" >&2; fail=1; }

if [ -f scenarios/run.sh ]; then
    docker cp scenarios "$c:/tmp/pg_wal_pressure-scenarios" >/dev/null
    if ! docker exec -e PGUSER=postgres -e PGDATABASE=postgres "$c" \
            sh -c 'cd /tmp/pg_wal_pressure-scenarios && ./run.sh'; then
        echo "the scenarios failed" >&2; fail=1
    fi
fi

if [ -f ci/repo-hooks.sh ]; then
    PGREG_MODE=host PGREG_CONTAINER="$c" PGREG_EXT=pg_wal_pressure ./ci/repo-hooks.sh checks || fail=1
fi

docker exec "$c" psql -X -U postgres -v ON_ERROR_STOP=1 -c "DROP EXTENSION pg_wal_pressure" >/dev/null
left=$(docker exec "$c" psql -X -U postgres -tAc "SELECT count(*) FROM pg_extension WHERE extname = 'pg_wal_pressure'")
[ "$left" = "0" ] || { echo "the extension survived DROP EXTENSION" >&2; fail=1; }

if [ -f scripts/sql/install.sql ] && [ -f scripts/sql/uninstall.sql ]; then
    docker cp scripts/sql/install.sql "$c:/tmp/install.sql" >/dev/null
    docker cp scripts/sql/uninstall.sql "$c:/tmp/uninstall.sql" >/dev/null
    docker exec "$c" psql -X -U postgres -f /tmp/install.sql >/dev/null
    got=$(docker exec "$c" psql -X -U postgres -tAc "SELECT extversion FROM pg_extension WHERE extname = 'pg_wal_pressure'")
    [ "$got" = "$want" ] || { echo "the install script did not create $want" >&2; fail=1; }
    docker exec "$c" psql -X -U postgres -f /tmp/uninstall.sql >/dev/null
    left=$(docker exec "$c" psql -X -U postgres -tAc "SELECT count(*) FROM pg_extension WHERE extname = 'pg_wal_pressure'")
    [ "$left" = "0" ] || { echo "the uninstall script left the extension installed" >&2; fail=1; }
fi

exit "$fail"
