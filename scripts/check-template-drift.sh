#!/usr/bin/env bash
# vendored from the extension template at bd86c2411bee; do not edit here.
# Edit the template and re-run its sync.sh for this repository.
# template-sha256: 2884d219caef09b4689b586c9c17f1ff27e94474300c1d2cc4c4ddde16ca2078
# check-template-drift.sh: the vendored half. Every shared file must match its own header and the
# manifest that sync.sh wrote. No network and no other repository.
set -uo pipefail
cd "$(dirname "$0")/.."
manifest=scripts/template-manifest
fail=0
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }
ok()  { printf '  ok    %s\n' "$1"; }

[ -f "$manifest" ] || { echo "  FAIL  $manifest is missing; run extension-template/sync.sh" >&2; exit 2; }
# Paths release.sh leaves out of the public tree (pgxn.toml [archive] leave_out, the internal CI
# folder, .mailmap). In a public tree they are absent by design, so a missing one is not a failure.
left_out_rules=$(./scripts/pgxn-meta.py --print-leave-out 2>/dev/null || true)
is_left_out() {
    local p=$1 r
    while IFS= read -r r; do
        [ -n "$r" ] || continue
        [ "$p" = "${r%/}" ] && return 0
        case "$r" in */) case "$p" in "$r"*) return 0;; esac;; esac
    done <<< "$left_out_rules"
    return 1
}
seen=$(mktemp); trap 'rm -f "$seen"' EXIT
while read -r path hash; do
    case "$path" in ''|'#'*) continue;; esac
    if [ ! -f "$path" ]; then
        if is_left_out "$path"; then ok "$path is left out of this public tree"; else bad "$path is missing"; fi
        continue
    fi
    if head -1 "$path" | grep -q '^#!'; then
        body=$( { head -1 "$path"; tail -n +5 "$path"; } | sha256sum | cut -d' ' -f1)
    else
        body=$(tail -n +4 "$path" | sha256sum | cut -d' ' -f1)
    fi
    header=$(sed -n '1,4p' "$path" | sed -n 's/^.*template-sha256: //p')
    [ "$body" = "$hash" ] || bad "$path body differs from the manifest"
    [ "$body" = "$header" ] || bad "$path header differs from its body"
    case " $(cat "$seen") " in *" $path "*) bad "$path appears more than once";; esac
    printf '%s\n' "$path" >> "$seen"
done < "$manifest"
# A manifest may not name a repository-owned path.
while read -r path hash; do
    case "$path" in ''|'#'*) continue;; esac
    for o in README.md CHANGELOG.md docs scripts/sql scenarios template.env; do
        case "$path" in "$o"|"$o"/*) bad "$path is repository-owned";; esac
    done
    case "$path" in test/*) [ "$path" = test/00_install.sql ] || bad "$path is repository-owned";; esac
done < "$manifest"
[ "$fail" -eq 0 ] && ok "the shared files match the manifest and their headers"
[ "$fail" -eq 0 ] && echo "template drift check passed" || echo "template drift check failed"
exit "$fail"
