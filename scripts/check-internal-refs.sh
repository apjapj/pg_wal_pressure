#!/usr/bin/env bash
# vendored from the extension template at f8692d148fee; do not edit here.
# Edit the template and re-run its sync.sh for this repository.
# template-sha256: 4435c125a91412966af67656239d8fd8c555df601a230e48b8d744120a9f0330
# Fail when a tracked file names an internal host, a private address, or a private repository.
# These files are published to GitHub; an internal DNS name is not a secret, but it does not belong
# in public history. Exclude the gitleaks config, which deliberately lists private ranges as secret
# keywords rather than as addresses, and the private name list itself.
#
# The generic rules (any *.lan host, the private address ranges) need nothing. The private
# repository names come from the "repo" entries of .forgejo/private-names.txt (or PRIVATE_NAMES),
# which never ships, so this file spells none of them; a public tree without the list runs the
# generic rules only. Split string fragments ('ab'"cd", "ab" + "cd") are joined before that scan.
set -euo pipefail

names_file=${PRIVATE_NAMES:-$PWD/.forgejo/private-names.txt}
generic='(\b[a-z0-9][a-z0-9.-]*\.lan\b|https?://[^[:space:]]*\.lan\b|\b192\.168\.|\b10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\b|\b172\.(1[6-9]|2[0-9]|3[01])\.)'
excl=(':!.gitleaks.toml' ':!.forgejo/private-names.txt')

bad=$(git grep -nI -E "$generic" -- . "${excl[@]}" 2>/dev/null || true)

repos=""
if [ -f "$names_file" ]; then
    repos=$(awk '$1 == "repo" { printf "%s%s", sep, $2; sep = "|" }' "$names_file")
fi
if [ -n "$repos" ]; then
    # Fragments are joined, across lines too ('a' 'b', 'a' + 'b', 'a' || 'b', backslash-newline), and
    # the right-hand boundary is letters only, so NAME_x and NAME2 are hits. File names count too.
    # The internal CI folder never ships (release.sh leaves it out), so it may name them.
    hits=$(git ls-files -z -- . "${excl[@]}" ':!.forgejo/' | python3 -c '
import re, sys
names = re.compile(r"(?<![a-z0-9])(?:" + sys.argv[1] + r")(?![a-z])", re.I)
JOIN = re.compile(r"""\\\r?\n|[\x27"][ \t]*(?:(?:\+|\|\|)[ \t]*)?(?:\\?\r?\n[ \t]*(?:(?:\+|\|\|)[ \t]*)?)*[\x27"]""")
for f in filter(None, sys.stdin.read().split("\0")):
    if names.search(f):
        print(f"{f}:0: file name"); continue
    try:
        t = open(f, "rb").read().decode("utf-8")
    except (OSError, UnicodeDecodeError):
        continue
    parts, pos, last = [], [], 0
    for m in JOIN.finditer(t):
        parts.append(t[last:m.start()]); pos.extend(range(last, m.start())); last = m.end()
    parts.append(t[last:]); pos.extend(range(last, len(t)))
    j = "".join(parts)
    for n in sorted({t.count("\n", 0, pos[m.start()]) + 1 for m in names.finditer(j)}):
        print(f"{f}:{n}: {t.splitlines()[n - 1][:160]}")
' "$repos")
    [ -z "$hits" ] || bad="${bad:+$bad
}$hits"
fi

if [ -n "$bad" ]; then
    printf '%s\n' "$bad" >&2
    echo "internal address or private repository in a tracked file" >&2
    exit 1
fi
