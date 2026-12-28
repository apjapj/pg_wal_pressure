#!/usr/bin/env bash
# check-upgrade.sh: prove the v0.1 upgrade state.
#
# v0.1.0 is the only released version of pg_wal_pressure. There is no older installable version and no
# update script, so the only upgrade path is the no-op from 0.1.0 to 0.1.0. This script proves that:
#   * pg_extension_update_paths() offers no path from a different source version;
#   * CREATE EXTENSION (default) and CREATE EXTENSION VERSION '0.1.0' plus ALTER EXTENSION UPDATE
#     leave the same extension version and the same member-object fingerprint.
#
# It uses two uniquely named scratch databases and removes exactly those two, by name, on exit. It
# never drops a database by pattern and never prunes. Needs a role that can CREATE DATABASE.
#
# Usage: ./scripts/check-upgrade.sh
#        PSQL=/path/to/psql ./scripts/check-upgrade.sh
set -euo pipefail
cd "$(dirname "$0")/.."

EXT=pg_wal_pressure
PSQL=${PSQL:-psql}
PSQL_BASE=("$PSQL" -X -q -v ON_ERROR_STOP=1 -At)
fresh="wal_upgrade_fresh_$$"
update="wal_upgrade_update_$$"
work=$(mktemp -d)
cleanup() {
    dropdb --if-exists "$fresh" >/dev/null 2>&1 || true
    dropdb --if-exists "$update" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

default=$("${PSQL_BASE[@]}" -d postgres -c \
    "SELECT default_version FROM pg_available_extensions WHERE name = '$EXT'")
[ -n "$default" ] || { echo "check-upgrade: $EXT is not installed on this server" >&2; exit 2; }

paths=$("${PSQL_BASE[@]}" -d postgres -c \
    "SELECT count(*) FROM pg_extension_update_paths('$EXT') WHERE source <> target")
echo "available $EXT $default; upgrade paths from another version: $paths"
[ "$paths" = "0" ] || {
    echo "check-upgrade: this release has an upgrade path; extend this check to exercise it" >&2
    exit 2
}

fingerprint_sql='
WITH ext AS (SELECT oid FROM pg_extension WHERE extname = $$pg_wal_pressure$$),
mem AS (
  SELECT classid, objid FROM pg_depend, ext
   WHERE refclassid = '"'"'pg_extension'"'"'::regclass
     AND refobjid = ext.oid AND deptype = '"'"'e'"'"'
), lines AS (
  SELECT '"'"'member '"'"' || pg_describe_object(classid, objid, 0) AS line FROM mem
  UNION ALL
  SELECT '"'"'routine '"'"' || p.oid::regprocedure || E'"'"'\n'"'"' || pg_get_functiondef(p.oid)
         || E'"'"'\nacl='"'"' || coalesce(p.proacl::text, '"'"'default'"'"')
         || E'"'"'\ncomment='"'"' || coalesce(obj_description(p.oid, '"'"'pg_proc'"'"'), '"'"''"'"')
    FROM mem m
    JOIN pg_proc p ON m.classid = '"'"'pg_proc'"'"'::regclass AND m.objid = p.oid
)
SELECT string_agg(line, E'"'"'\n'"'"' ORDER BY line) FROM lines;'

fingerprint() {
    "${PSQL_BASE[@]}" -d "$1" -c "$fingerprint_sql"
}

createdb "$fresh"
"${PSQL_BASE[@]}" -d "$fresh" -c "CREATE EXTENSION $EXT"
createdb "$update"
"${PSQL_BASE[@]}" -d "$update" -c "CREATE EXTENSION $EXT VERSION '$default'" \
    -c "ALTER EXTENSION $EXT UPDATE"

fresh_version=$("${PSQL_BASE[@]}" -d "$fresh" -c \
    "SELECT extversion FROM pg_extension WHERE extname = '$EXT'")
update_version=$("${PSQL_BASE[@]}" -d "$update" -c \
    "SELECT extversion FROM pg_extension WHERE extname = '$EXT'")
[ "$fresh_version" = "$default" ] || { echo "check-upgrade: fresh version $fresh_version != $default" >&2; exit 1; }
[ "$update_version" = "$default" ] || { echo "check-upgrade: updated version $update_version != $default" >&2; exit 1; }

fingerprint "$fresh" > "$work/fresh.fingerprint"
fingerprint "$update" > "$work/update.fingerprint"
if diff -u --label "fresh $default" --label "explicit $default + ALTER EXTENSION UPDATE" \
        "$work/fresh.fingerprint" "$work/update.fingerprint"; then
    echo "ok    fresh $default and explicit $default + ALTER EXTENSION UPDATE have identical members"
else
    echo "FAIL  the two $default installations differ" >&2
    exit 1
fi
