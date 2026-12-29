#!/usr/bin/env bash
# ci/repo-hooks.sh setup|checks: pg_wal_pressure's repository-owned CI steps.
#
# checks runs the release checks (overhead benchmark, upgrade and uninstall), the primary/delayed-
# standby fixture, the failing-then-recovered archive fixture and the forced-checkpoint fixture
# against the job's PostgreSQL. The recorded defects run from ci/in-container.sh itself
# (defects/majors). The fixtures start their own
# clusters with initdb, so they run where the job has its own server binaries: the container matrix
# and host-mode ci/job.sh. The 14 and 18 runner jobs keep pgTAP only, as before.
set -uo pipefail
cd "$(dirname "$0")/.."
phase=${1:?usage: repo-hooks.sh setup|checks}
mode=${PGREG_MODE:-container}
major() { pg_config --version | sed -n 's/^PostgreSQL \([0-9][0-9]*\).*/\1/p'; }

case "$phase" in
    setup)
        # Host mode: ci/job.sh copied only the default version script. The upgrade check needs the
        # 0.1.0 script (in previous/) and the update script too.
        if [ "$mode" = host ]; then
            c=${PGREG_CONTAINER:?host mode needs PGREG_CONTAINER}
            extdir="$(docker exec "$c" pg_config --sharedir)/extension"
            for f in pg_wal_pressure--*.sql previous/pg_wal_pressure--*.sql; do
                [ -f "$f" ] || continue
                docker cp "$f" "$c:$extdir/${f##*/}" >/dev/null || exit 1
            done
        fi
        exit 0 ;;
    checks) ;;
    *) echo "repo-hooks: unknown phase $phase" >&2; exit 2 ;;
esac

fail=0
case "$mode" in
    container)
        v=$(major)
        ./ci/release-checks.sh "$v" || { echo "the release checks failed" >&2; fail=1; }
        ./ci/standby.sh "$v" || { echo "the standby fixture failed" >&2; fail=1; }
        ./ci/archive.sh "$v" || { echo "the archive fixture failed" >&2; fail=1; }
        ./ci/checkpoints.sh "$v" || { echo "the checkpoint fixture failed" >&2; fail=1; }
        ;;
    host)
        c=${PGREG_CONTAINER:?host mode needs PGREG_CONTAINER}
        v=$(docker exec "$c" pg_config --version | sed -n 's/^PostgreSQL \([0-9][0-9]*\).*/\1/p')
        docker cp . "$c:/tmp/pwp-stage" >/dev/null
        docker exec "$c" chown -R postgres:postgres /tmp/pwp-stage
        docker exec -e PGHOST=localhost -e PGPASSWORD=test -e PGUSER=postgres -e PGDATABASE=postgres \
            "$c" sh -c "cd /tmp/pwp-stage && ./ci/release-checks.sh $v" \
            || { echo "the release checks failed" >&2; fail=1; }
        docker exec -u postgres -e PGDATABASE=postgres "$c" sh -c "cd /tmp/pwp-stage && ./ci/standby.sh $v" \
            || { echo "the standby fixture failed" >&2; fail=1; }
        docker exec -u postgres "$c" sh -c "cd /tmp/pwp-stage && ./ci/archive.sh $v" \
            || { echo "the archive fixture failed" >&2; fail=1; }
        docker exec -u postgres "$c" sh -c "cd /tmp/pwp-stage && ./ci/checkpoints.sh $v" \
            || { echo "the checkpoint fixture failed" >&2; fail=1; }
        ;;
    runner) echo "repo-hooks: the release checks and fixtures run in the container matrix" ;;
    *) echo "repo-hooks: unknown PGREG_MODE $mode" >&2; exit 2 ;;
esac
exit "$fail"
