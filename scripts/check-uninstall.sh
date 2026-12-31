#!/usr/bin/env bash
# check-uninstall.sh: prove that DROP EXTENSION and the script pair leave no extension objects.
#
# It creates one uniquely named scratch database, installs the extension, records its schema and
# member count, drops it, then checks that the extension, its two readers and every wal_pressure_*
# relation are gone. It repeats the same checks after scripts/sql/install.sql and
# scripts/sql/uninstall.sql. It removes exactly that one database by name on exit; it never drops a
# database by pattern and never prunes. Needs a role that can CREATE DATABASE.
#
# Usage: ./scripts/check-uninstall.sh
#        PSQL=/path/to/psql ./scripts/check-uninstall.sh
set -euo pipefail
cd "$(dirname "$0")/.."

EXT=pg_wal_pressure
PSQL=${PSQL:-psql}
PSQL_BASE=("$PSQL" -X -q -v ON_ERROR_STOP=1 -At)
db="wal_uninstall_$$"
cleanup() {
    dropdb --if-exists "$db" >/dev/null 2>&1 || true
}
trap cleanup EXIT

count() {
    "${PSQL_BASE[@]}" -d "$db" -c "$1"
}

createdb "$db"
"${PSQL_BASE[@]}" -d "$db" -c "CREATE EXTENSION $EXT"
schema=$(count "SELECT n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace WHERE e.extname='$EXT'")
version=$(count "SELECT extversion FROM pg_extension WHERE extname='$EXT'")
members=$(count "SELECT count(*) FROM pg_depend WHERE refclassid='pg_extension'::regclass AND refobjid=(SELECT oid FROM pg_extension WHERE extname='$EXT') AND deptype='e'")
[ -n "$schema" ] || { echo "check-uninstall: cannot read the extension schema" >&2; exit 2; }
[ "$members" -gt 0 ] || { echo "check-uninstall: the installed extension has no members" >&2; exit 1; }
echo "installed $EXT $version in $schema with $members extension members"

"${PSQL_BASE[@]}" -d "$db" -c "DROP EXTENSION $EXT"
check_absent() {
    local label=$1
    local ext funcs rels
    ext=$(count "SELECT count(*) FROM pg_extension WHERE extname='$EXT'")
    funcs=$(count "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
                    WHERE n.nspname='$schema' AND p.proname LIKE 'wal_pressure%'")
    rels=$(count "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
                   WHERE n.nspname='$schema' AND c.relname LIKE 'wal_pressure%'")
    [ "$ext" = 0 ] || { echo "check-uninstall: $label left an extension row" >&2; exit 1; }
    [ "$funcs" = 0 ] || { echo "check-uninstall: $label left wal_pressure readers" >&2; exit 1; }
    [ "$rels" = 0 ] || { echo "check-uninstall: $label left wal_pressure relations" >&2; exit 1; }
    echo "ok    $label left no extension, readers or relations"
}
check_absent "DROP EXTENSION"

"$PSQL" -X -q -v ON_ERROR_STOP=1 -d "$db" -f scripts/sql/install.sql
script_version=$(count "SELECT extversion FROM pg_extension WHERE extname='$EXT'")
[ "$script_version" = "$version" ] || { echo "check-uninstall: install.sql created $script_version" >&2; exit 1; }
echo "install.sql created $script_version"
"$PSQL" -X -q -v ON_ERROR_STOP=1 -d "$db" -f scripts/sql/uninstall.sql
check_absent "the install/uninstall script pair"
