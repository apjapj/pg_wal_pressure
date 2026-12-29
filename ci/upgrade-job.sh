#!/usr/bin/env bash
# vendored from the extension template at f8692d148fee; do not edit here.
# Edit the template and re-run its sync.sh for this repository.
# template-sha256: 380cbd39e99b442e94b162029ccd3dfbd52f732f448d0753ead3e3518bcf9924
# ci/upgrade-job.sh: run pg_upgrade --check from PG_FROM to PG_TO.
#
# Run inside a pg-upgrade:<from>-<to> image. The checkout supplies the extension files; both
# majors receive the same control and SQL files so the check sees one installed version. The job
# uses two temporary clusters, a local socket and no published port. It never starts the new
# cluster for the check and never runs pg_upgrade without --check.
set -euo pipefail

from=${PG_FROM:?PG_FROM is required}
to=${PG_TO:?PG_TO is required}
ext=${EXT:-pg_wal_pressure}
src=${EXT_SRC:-$PWD}
from_num=${from%%[a-z]*}
to_num=${to%%[a-z]*}
oldbin="/usr/lib/postgresql/$from_num/bin"
newbin="/usr/lib/postgresql/$to_num/bin"
work=$(mktemp -d "/tmp/upgrade-${from}-${to}.XXXXXX")
port=${UPGRADE_PORT:-55432}
socket="$work/socket"
olddata="$work/old"
newdata="$work/new"

cleanup() {
    if [ -d "$olddata" ]; then
        runuser -u postgres -- "$oldbin/pg_ctl" -D "$olddata" -m immediate -w -t 20 stop >/dev/null 2>&1 || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT

[ -x "$oldbin/pg_upgrade" ] || [ -x "$newbin/pg_upgrade" ] || {
    echo "upgrade-job: no pg_upgrade binary for $from or $to" >&2; exit 2;
}
[ -f "$src/$ext.control" ] || { echo "upgrade-job: $src/$ext.control is missing" >&2; exit 2; }

install -d -m 0700 "$socket"
chown postgres:postgres "$socket" "$work"
for bin in "$oldbin" "$newbin"; do
    dir=$("$bin/pg_config" --sharedir)/extension
    install -d -m 0755 "$dir"
    cp "$src/$ext.control" "$dir/"
    for sql in "$src/$ext"--*.sql; do
        [ -e "$sql" ] && cp "$sql" "$dir/"
    done
done

runuser -u postgres -- "$oldbin/initdb" -D "$olddata" -A trust --no-locale --data-checksums >"$work/initdb-old.log" 2>&1
cat >> "$olddata/postgresql.conf" <<CONF
listen_addresses = ''
port = $port
unix_socket_directories = '$socket'
CONF
runuser -u postgres -- "$oldbin/pg_ctl" -D "$olddata" -l "$work/old.log" -w -t 60 start >/dev/null
runuser -u postgres -- "$oldbin/psql" -X -q -v ON_ERROR_STOP=1 -h "$socket" -p "$port" -d postgres \
    -c "CREATE EXTENSION \"$ext\"" >/dev/null
runuser -u postgres -- "$oldbin/pg_ctl" -D "$olddata" -m fast -w -t 20 stop >/dev/null

runuser -u postgres -- "$newbin/initdb" -D "$newdata" -A trust --no-locale >"$work/initdb-new.log" 2>&1

cd "$work"
set +e
out=$(runuser -u postgres -- timeout 120 "$newbin/pg_upgrade" --check \
    -b "$oldbin" -B "$newbin" -d "$olddata" -D "$newdata" \
    -U postgres -s "$socket" 2>&1)
rc=$?
set -e
printf '%s\n' "$out"
[ "$rc" -eq 0 ] || { echo "upgrade-job: pg_upgrade --check failed with $rc" >&2; exit "$rc"; }
echo "upgrade-job: pg_upgrade --check passed for $ext $from -> $to"
