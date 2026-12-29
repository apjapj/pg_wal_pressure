#!/usr/bin/env bash
# vendored from the extension template at f8692d148fee; do not edit here.
# Edit the template and re-run its sync.sh for this repository.
# template-sha256: 3625bd83aeb091b445b45cee9971c20575edf19e54eb77ce1006c32641196673
# check-ci-contract.sh: static checks of the shared CI files. Read-only; no database, no Docker.
set -uo pipefail
cd "$(dirname "$0")/.."
fail=0
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }
ok()  { printf '  ok    %s\n' "$1"; }

if grep -q 'Looks like you planned' ci/job.sh && grep -q 'Looks like you planned' ci/in-container.sh; then
    ok "both runners fail on a pgTAP plan mismatch"
else
    bad "a runner does not fail on a pgTAP plan mismatch ('Looks like you planned')"
fi
if grep -q 'not ok' ci/job.sh && grep -q 'not ok' ci/in-container.sh; then
    ok "both runners fail on a failing assertion"
else
    bad "a runner does not fail on a failing assertion"
fi

if grep -q -- '--config' ci/report-failure.sh && grep -q 'mktemp' ci/report-failure.sh \
   && ! grep -q -- '-H "Authorization' ci/report-failure.sh; then
    ok "the failure helper keeps the credential out of curl argv and uses temporary paths"
else
    bad "the failure helper exposes the credential, uses a fixed path, or lacks a temporary config"
fi

if [ ! -f .forgejo/workflows/ci.yml ]; then
    ok "no internal CI workflow in this tree (a public tree); its checks are skipped"
elif grep -q '^  failure-status:' .forgejo/workflows/ci.yml \
   && grep -q 'if: failure()' .forgejo/workflows/ci.yml \
   && grep -q 'runs-on: docker' .forgejo/workflows/ci.yml; then
    ok "one native failure-status job covers the install jobs"
else
    bad "the native failure-status job is missing or does not cover the jobs"
fi

if grep -q 'check-template-drift.sh' scripts/lint.sh; then
    ok "lint calls the template drift check"
else
    bad "lint does not call the template drift check"
fi
if grep -q 'draft' scripts/lint.sh && grep -q 'no code' scripts/lint.sh; then
    ok "lint checks that a design note is not still draft once code exists"
else
    bad "lint does not check the design status against the code"
fi
if grep -q 'scenarios/\*.sh' scripts/lint.sh; then
    ok "lint parses the scenario shell scripts"
else
    bad "lint does not parse the scenario shell scripts"
fi

[ "$fail" -eq 0 ] && echo "CI contract checks passed" || echo "CI contract checks failed"
exit "$fail"
