#!/usr/bin/env bash
# vendored from the extension template at f8692d148fee; do not edit here.
# Edit the template and re-run its sync.sh for this repository.
# template-sha256: 744263359fac57fa10ef608e2a7e812f72e41cac2c0f6cd048bf9af24b89380b
# check-contract.sh: the stage contract, read from the repository-owned scripts/contract.conf.
#
# One shared file for every stage. Keys (a key may repeat):
#   forbid_notify = yes            no NOTIFY or pg_notify anywhere
#   forbid_table = <name>          no CREATE [UNLOGGED|TEMP|TEMPORARY] TABLE whose name contains it
#   require_table = <name>         this table must be created
#   require_notify = <channel>     pg_notify must be called on this channel
#   require_payload = <literal>    this literal must appear in the release SQL
set -uo pipefail
cd "$(dirname "$0")/.."
conf=scripts/contract.conf
[ -f "$conf" ] || { echo "check-contract: no $conf" >&2; exit 2; }
fail=0
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }
ok()  { printf '  ok    %s\n' "$1"; }

forbid_notify=0
forbid_tables=(); require_tables=(); require_payloads=()
require_notify=""
while IFS='=' read -r key value; do
    key=$(printf '%s' "$key" | tr -d '[:space:]')
    value=$(printf '%s' "$value" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    case "$key" in ''|'#'*) continue;; esac
    case "$key" in
        forbid_notify) [ "$value" = yes ] && forbid_notify=1 ;;
        forbid_table)  forbid_tables+=("$value") ;;
        require_table) require_tables+=("$value") ;;
        require_notify) require_notify="$value" ;;
        require_payload) require_payloads+=("$value") ;;
        *) bad "$conf has an unknown key: $key" ;;
    esac
done < "$conf"

files=(pg_wal_pressure--*.sql scripts/sql/*.sql)
for f in "${files[@]}"; do
    [ -f "$f" ] || continue
    # Join lines first: a CREATE and its TABLE can be split, and a regular expression that does not
    # cross a newline misses it. The optional modifiers are the 2026-10-26 fix.
    norm=$(tr '\n' ' ' < "$f" | sed 's/[[:space:]]\+/ /g')
    if [ "$forbid_notify" -eq 1 ]; then
        if printf '%s' "$norm" | grep -qE '(^|[^A-Za-z_])NOTIFY([[:space:]]|$)|pg_notify[[:space:]]*\('; then
            bad "$f contains a NOTIFY or pg_notify call"
        fi
    fi
    if printf '%s' "$norm" | grep -qiE '(^|[^A-Za-z_])(LISTEN|UNLISTEN)[[:space:]]'; then
        bad "$f contains a LISTEN or UNLISTEN"
    fi
    for t in "${forbid_tables[@]}"; do
        if printf '%s' "$norm" | grep -qiE "CREATE[[:space:]]+(UNLOGGED[[:space:]]+|TEMP[[:space:]]+|TEMPORARY[[:space:]]+)?TABLE[[:space:]]+(IF[[:space:]]+NOT[[:space:]]+EXISTS[[:space:]]+)?[^;]*${t}"; then
            bad "$f creates a forbidden table (${t}), including unlogged, temporary or multi-line"
        fi
    done
done

# The require_* checks apply to the full version scripts only: uninstall.sql is a DROP script,
# install.sql is a copy, and an update script (pg_wal_pressure--<from>--<to>.sql) carries only the change, so
# none of them is the definition of the stage. The forbid_* checks above still read all of them.
for f in pg_wal_pressure--*.sql; do
    [ -f "$f" ] || continue
    case "$f" in pg_wal_pressure--*--*.sql) continue;; esac
    norm=$(tr '\n' ' ' < "$f" | sed 's/[[:space:]]\+/ /g')
    for t in "${require_tables[@]}"; do
        printf '%s' "$norm" | grep -qiE "CREATE[[:space:]]+TABLE[[:space:]]+(IF[[:space:]]+NOT[[:space:]]+EXISTS[[:space:]]+)?[^;]*${t}" \
            || bad "$f does not create the required table ${t}"
    done
    if [ -n "$require_notify" ]; then
        grep -q "pg_notify[[:space:]]*('$require_notify'" "$f" \
            || bad "$f has no pg_notify on the $require_notify channel"
    fi
    for p in "${require_payloads[@]}"; do
        grep -Fq "$p" "$f" || bad "$f is missing the payload field $p"
    done
done
[ "$fail" -eq 0 ] && ok "the contract in scripts/contract.conf holds"
[ "$fail" -eq 0 ] && echo "contract check passed" || echo "contract check failed"
exit "$fail"
