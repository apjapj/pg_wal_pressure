#!/usr/bin/env bash
# vendored from the extension template at aef055d86ed9; do not edit here.
# Edit the template and re-run its sync.sh for this repository.
# template-sha256: ab6a3c1e4d821fe80e7cc853fc047c1fbc8e265c277ffead54546e8207abe83c
# ci/check-planted-binding.sh: fail if a fresh install or an update binds a planted operator or
# function. Run by ci/in-container.sh against its private cluster (PGHOST, PGPORT and PGUSER set).
#
# Views, column defaults, CHECK constraints, generated columns, index expressions and SQL-standard
# bodies bind their operators and functions once, when they are created, under the installer's
# search_path. Someone who can create objects in the install schema before an install or update can
# plant a better match there, and it stays bound: a superuser who later reads the view or inserts the
# row runs it. The static rule in scripts/check-public-release.sh reads the text; this check asks the
# catalog. It plants operators and functions (ci/plant-binding.sql) in the install schema, installs
# the extension, and fails if pg_depend shows anything depending on a plant. Then, for every update
# script to default_version, it installs the old version, plants, updates and looks again; and it
# plants first, installs the old version, updates and looks again, so an old binding the update does
# not repair fails too.
set -uo pipefail
cd "$(dirname "$0")/.."
ext=pg_wal_pressure
want=$(sed -n "s/^default_version *= *'\([^']*\)'/\1/p" "$ext.control")
schema=${PLANT_SCHEMA:-public}
# The function names the scripts call: every identifier followed by "(", qualified or not. A name
# the catalog does not have plants nothing.
scripts=("$ext--$want.sql"); for u in "$ext"--*--"$want".sql; do [ -e "$u" ] && scripts+=("$u"); done
names=$(cat "${scripts[@]}" 2>/dev/null | grep -oiE '\b[a-z_][a-z0-9_]*[[:space:]]*\(' | tr -d '( \t' | tr 'A-Z' 'a-z' | sort -u | paste -sd, -)

bound_sql="
SELECT pg_catalog.format('BOUND %s -> %s', pg_catalog.pg_describe_object(d.classid, d.objid, d.objsubid),
                          pg_catalog.pg_describe_object(d.refclassid, d.refobjid, 0))
  FROM pg_catalog.pg_depend d
  JOIN pg_temp.planted p ON p.oid OPERATOR(pg_catalog.=) d.refobjid
   AND d.refclassid OPERATOR(pg_catalog.=) (CASE p.kind WHEN 'operator' THEN 'pg_catalog.pg_operator' ELSE 'pg_catalog.pg_proc' END)::pg_catalog.regclass
 WHERE NOT (d.classid OPERATOR(pg_catalog.=) ANY (ARRAY['pg_catalog.pg_operator', 'pg_catalog.pg_proc']::pg_catalog.regclass[])
            AND d.objid OPERATOR(pg_catalog.=) ANY (SELECT oid FROM pg_temp.planted))
 ORDER BY 1;"

fail=0
run() {   # database, label, SQL before the plant, SQL after it
    local db=$1 label=$2 before=$3 after=$4 out rc
    psql -X -q -d postgres -c "DROP DATABASE IF EXISTS $db" -c "CREATE DATABASE $db" >/dev/null || { fail=1; return; }
    out=$( { printf '%s\n' "$before"; printf '\\set schema %s\n\\set names %s\n' "$schema" "${names:-x}"
             cat ci/plant-binding.sql; printf '%s\n' "$after" "$bound_sql"; } \
           | psql -X -At -v ON_ERROR_STOP=1 -d "$db" 2>&1 ); rc=$?
    psql -X -q -d postgres -c "DROP DATABASE IF EXISTS $db" >/dev/null
    printf '%s\n' "$out" | grep -E '^planted ' | sed "s/^/planted binding: $label: /"
    if [ "$rc" -ne 0 ]; then
        # With the plants in place the script itself can fail on one, for example a planted
        # function where it calls an aggregate; that is a finding too.
        echo "planted binding: $label: FAIL, the script did not run with the plants in place (rc $rc);"
        echo "planted binding: $label: it probably picked one up. The error:"
        printf '%s\n' "$out" | grep -vE '^(planted |SET$|CREATE TABLE$|SELECT [0-9]+$|DO$|INSERT )' | tail -8 | sed 's/^/  /'; fail=1
    elif printf '%s\n' "$out" | grep -q '^BOUND '; then
        echo "planted binding: $label: FAIL, these objects bound a planted operator or function:"
        printf '%s\n' "$out" | grep '^BOUND ' | sed 's/^BOUND /  /'; fail=1
    else
        echo "planted binding: $label: ok, nothing bound a plant"
    fi
}

run plant_install "install $want" "" "CREATE EXTENSION $ext CASCADE;"
for u in "$ext"--*--"$want".sql; do
    [ -e "$u" ] || continue
    from=${u#"$ext--"}; from=${from%"--$want.sql"}
    run plant_update "update $from -> $want" "CREATE EXTENSION $ext VERSION '$from' CASCADE;" "ALTER EXTENSION $ext UPDATE TO '$want';"
    # Planted before the old install too: an object the old version bound to a plant must be repaired
    # by the update, or it stays bound on every server that installed the old version.
    run plant_update "plant, install $from, update -> $want" "" "CREATE EXTENSION $ext VERSION '$from' CASCADE; ALTER EXTENSION $ext UPDATE TO '$want';"
done
exit "$fail"
