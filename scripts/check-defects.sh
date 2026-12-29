#!/usr/bin/env bash
# vendored from the extension template at f8692d148fee; do not edit here.
# Edit the template and re-run its sync.sh for this repository.
# template-sha256: 58d2c87cc4e6f9bafb1ac3f1b386666f91f13aa3e8cef61eb6f5ae5ab076916c
# check-defects.sh [--local|--container] [<postgres major>]: re-inject each recorded defect and
# require the test that first caught it to fail again.
#
# A bug fixed today can be reintroduced tomorrow, and nothing notices unless something puts it back.
# Each defects/<id>.patch reverts one fix in the release script, and its .meta names the test that
# must fail while the patch is applied (`test=test/NN_name.sql`). Every defect runs the test on the
# pristine script first (the control, which must pass) and then on the patched script (which must
# fail).
#
# A test counts as failed when it prints "not ok", a pgTAP plan complaint, or when psql exits
# non-zero. The last matters: a patched bug that makes the test raise an error stops it before pgTAP
# prints its summary, and a runner that only looks for "not ok" reports that defect as missed.
#
# A defect whose check only applies on some majors (a check gated on the source major, say) names
# them in its .meta as `majors=17 18`. On any other major it is reported as skipped, not missed. A
# defect whose majors= shares no major with the ones CI runs (defects/majors, or 19 when that file
# is absent) would never run, so that is a hard failure.
#
# Repository-owned inputs, all optional:
#   defects/setup.sql   run in each fresh database before CREATE EXTENSION pg_wal_pressure; create what the
#                       tests need besides pgtap there (dblink, pg_stat_statements, ...)
#   test/fixtures/      every *.control and *.sql below it is copied into the server's extension
#                       directory in container mode (in CI, make install or ci/repo-hooks.sh places them)
#
# Container mode builds ci/Dockerfile and uses a throwaway server. Local mode uses the server the
# caller points libpq at, with the extension installed by `make install`; it swaps the release
# script in the sharedir and restores it on exit. ci/in-container.sh runs local mode.
set -uo pipefail

mode=auto
case "${1:-}" in
    --local)     mode=local; shift ;;
    --container) mode=container; shift ;;
esac
v=${1:-}
case "$mode" in
    container) [ -n "$v" ] || { echo "usage: check-defects.sh [--local|--container] <postgres major>" >&2; exit 2; } ;;
esac
cd "$(dirname "$0")/.." || exit 1

if [ "$mode" = auto ]; then
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then mode=container; else mode=local; fi
    [ "$mode" = local ] || [ -n "$v" ] || { echo "usage: check-defects.sh [--local|--container] <postgres major>" >&2; exit 2; }
fi

ext=pg_wal_pressure
default_version=$(sed -n "s/^default_version[[:space:]]*=[[:space:]]*'\([^']*\)'.*/\1/p" "$ext.control" | head -1)
script="$ext--${default_version}.sql"
[ -f "$script" ] || { echo "check-defects.sh: $script is missing" >&2; exit 1; }
setup=""; [ -f defects/setup.sql ] && setup=defects/setup.sql

container=""; extdir=""; psql_cmd=(); backup=""; test_root=.
if [ "$mode" = container ]; then
    command -v docker >/dev/null 2>&1 || { echo "check-defects.sh --container: docker is not on PATH" >&2; exit 1; }
    docker info >/dev/null 2>&1 || { echo "check-defects.sh --container: the docker daemon is not answering" >&2; exit 1; }
    apt_major=${v%%rc*}; apt_major=${apt_major%%beta*}; apt_major=${apt_major%%.*}
    image="pg-test-wal_pressure-defects:$v"
    container="pg-test-wal_pressure-defects-$v-$$"
    docker build -q --build-arg PG_MAJOR="$v" --build-arg APT_MAJOR="$apt_major" -t "$image" ci/ >/dev/null || exit 1
    docker rm -f -v "$container" >/dev/null 2>&1 || true
    docker run -d --rm --name "$container" -e POSTGRES_PASSWORD=test "$image" >/dev/null || exit 1
    trap 'docker rm -f -v "$container" >/dev/null 2>&1' EXIT
    for _ in $(seq 1 90); do docker exec "$container" pg_isready -U postgres -q && break; sleep 1; done
    sleep 2
    extdir="$(docker exec "$container" pg_config --sharedir)/extension"
    docker cp "$ext.control" "$container:$extdir/$ext.control" >/dev/null
    docker exec "$container" mkdir -p /tmp/defects-repo
    docker cp test "$container:/tmp/defects-repo/test" >/dev/null
    [ -n "$setup" ] && docker cp defects "$container:/tmp/defects-repo/defects" >/dev/null
    if [ -d test/fixtures ]; then
        # Every fixture control and script, at any depth (pg_migration_guard keeps a stand-in
        # extension in its own subdirectory). In CI, make install or ci/repo-hooks.sh places them.
        docker exec "$container" sh -c "find /tmp/defects-repo/test/fixtures -type f \( -name '*.control' -o -name '*.sql' \) -exec cp {} '$extdir/' \;"
    fi
    docker exec "$container" chown -R postgres /tmp/defects-repo
    test_root=/tmp/defects-repo
    psql_cmd=(docker exec -i -u postgres "$container" psql -X -q -v ON_ERROR_STOP=1 -U postgres)
    put() { docker cp "$1" "$container:$extdir/$script" >/dev/null; }
else
    command -v pg_config >/dev/null 2>&1 || { echo "check-defects.sh --local: pg_config is not on PATH" >&2; exit 1; }
    extdir=$(pg_config --sharedir)/extension
    [ -w "$extdir/$script" ] || { echo "check-defects.sh --local: $extdir/$script is not writable; run make install as the owner" >&2; exit 1; }
    psql_cmd=(psql -X -q -v ON_ERROR_STOP=1)
    backup=$(mktemp)
    cp "$extdir/$script" "$backup"
    trap 'cp "$backup" "$extdir/$script" >/dev/null 2>&1; rm -f "$backup"' EXIT
    put() { cp "$1" "$extdir/$script"; }
fi

# Which majors CI runs the defects on (ci/in-container.sh reads the same file), and which major this
# server is.
ci_majors=19
if [ -f defects/majors ]; then
    ci_majors=$(sed 's/#.*//' defects/majors | tr -s ' \t\n' ' '); ci_majors=$(echo $ci_majors)
fi
server_major=$("${psql_cmd[@]}" -d postgres -tA -c "SELECT current_setting('server_version_num')::int / 10000") || {
    echo "check-defects.sh: could not read the server major" >&2; exit 1; }

db="wal_pressure_defect_$$"
drop_db() { "${psql_cmd[@]}" -d postgres -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" >/dev/null 2>&1 || true; }
make_db_from() {
    drop_db
    "${psql_cmd[@]}" -d postgres -c "CREATE DATABASE $db" >/dev/null || return 1
    "${psql_cmd[@]}" -d "$db" -c 'CREATE EXTENSION IF NOT EXISTS pgtap' >/dev/null || return 1
    if [ -n "$setup" ]; then
        "${psql_cmd[@]}" -d "$db" -f "$test_root/$setup" >/dev/null || return 1
    fi
    put "$1"
    "${psql_cmd[@]}" -d "$db" -c "CREATE EXTENSION $ext" >/dev/null || return 1
}
run_test() {
    local body rc
    body=$("${psql_cmd[@]}" -d "$db" -f "$1" 2>&1); rc=$?
    printf '%s\n' "$body"
    [ "$rc" -eq 0 ] || return 1
    case "$body" in *"not ok"*|*"Looks like you planned"*|*"Bad plan"*) return 1;; esac
    return 0
}

out=$(mktemp -d)
total=0; caught=0; missed=0; norun=0; skipped=0; hard_fail=0
for patch in defects/*.patch; do
    [ -e "$patch" ] || continue
    id=$(basename "$patch" .patch)
    meta="defects/$id.meta"
    total=$((total+1))
    test_file=$(sed -n 's/^test=//p' "$meta" 2>/dev/null | head -1)
    if [ -z "$test_file" ] || [ ! -f "$test_file" ]; then
        echo "  $id: COULD-NOT-RUN (no existing test= in $meta)"
        norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue
    fi
    test_path="$test_root/$test_file"
    want=$(sed -n 's/^majors=//p' "$meta" | head -1); want=$(echo $want)
    if [ -n "$want" ]; then
        case "$want" in *[!0-9\ ]*) echo "  $id: COULD-NOT-RUN (majors= must list major numbers: '$want')"
            norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue ;; esac
        overlap=""
        for m in $want; do case " $ci_majors " in *" $m "*) overlap=yes ;; esac; done
        if [ -z "$overlap" ]; then
            echo "  $id: COULD-NOT-RUN (majors=$want shares no major with the CI majors '$ci_majors'; it would never run)"
            norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue
        fi
        case " $want " in
            *" $server_major "*) ;;
            *) echo "  $id: skipped on $server_major (majors=$want)"; skipped=$((skipped+1)); continue ;;
        esac
    fi

    if ! make_db_from "$script"; then
        echo "  $id: COULD-NOT-RUN (the pristine extension could not be installed)"
        norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue
    fi
    if ! run_test "$test_path" >"$out/control.out" 2>&1; then
        echo "  $id: COULD-NOT-RUN (the control failed on the clean tree)"
        grep -E 'not ok|ERROR' "$out/control.out" | tail -3 | sed 's/^/        /'
        norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue
    fi

    rm -rf "$out/tree"; mkdir "$out/tree"
    cp "$script" "$out/tree/$script"
    if ! patch -s -p1 -d "$out/tree" < "$patch"; then
        echo "  $id: COULD-NOT-RUN (the patch does not apply)"
        norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue
    fi
    if ! make_db_from "$out/tree/$script"; then
        echo "  $id: COULD-NOT-RUN (the patched extension could not be installed)"
        norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue
    fi

    if run_test "$test_path" >"$out/patched.out" 2>&1; then
        echo "  $id: MISSED (the defect does not make $test_file fail)"
        missed=$((missed+1))
    else
        echo "  $id: caught (the defect makes $test_file fail)"
        caught=$((caught+1))
    fi
done

drop_db
rm -rf "$out"
echo
echo "defects ($mode, PostgreSQL $server_major): $caught of $((total-skipped)) caught, $missed missed, $norun could-not-run, $skipped skipped by majors="
[ "$missed" -eq 0 ] && [ "$hard_fail" -eq 0 ] || exit 1
exit 0
