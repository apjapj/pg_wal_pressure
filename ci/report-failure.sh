#!/usr/bin/env bash
# vendored from the extension template at aef055d86ed9; do not edit here.
# Edit the template and re-run its sync.sh for this repository.
# template-sha256: 56bd4c209041d41c7054f6da2a8aa3ed54b575951090a58bb66363ab091b890b
# report-failure.sh: post one short commit status when CI fails, if the job token allows it.
#
# This is a convenience signal, not the gate. The job's own exit status is the gate. If the token is
# absent or lacks status write, the script says so and exits 0; it must never turn a failure into a
# success or a success into a failure. The token is kept out of curl's argv.
#
# The workflow calls this from one native failure-status job, not from the pg-test containers.
# That job passes RUN_ID; the script asks Forgejo which jobs in that run failed, and names them in
# a single status. It does not need curl inside a database image.
set -uo pipefail

token=${GITHUB_TOKEN:-}
api=${GITHUB_API_URL:-}
repo=${GITHUB_REPOSITORY:-}
sha=${GITHUB_SHA:-}
run_id=${RUN_ID:-${GITHUB_RUN_ID:-}}

if [ -z "$token" ] || [ -z "$api" ] || [ -z "$repo" ] || [ -z "$sha" ]; then
    echo "commit status: job token or runner context is missing; skipping"
    exit 0
fi

tmp=$(mktemp -d) || exit 0
trap 'rm -rf "$tmp"' EXIT
config="$tmp/curl.conf"
body="$tmp/body.json"
response="$tmp/response.json"
jobs_json="$tmp/jobs.json"
printf 'header = "Authorization: token %s"\n' "$token" > "$config"
chmod 600 "$config"

api=${api%/}
case "$api" in
    */api/v1) ;;
    *) api="$api/api/v1" ;;
esac

failed=""
if [ -n "$run_id" ]; then
    jobs_code=$(curl -sS --max-time 20 --config "$config" -o "$jobs_json" -w '%{http_code}' \
        "$api/repos/$repo/actions/runs/$run_id/jobs" 2>/dev/null || true)
    if [ "$jobs_code" = "200" ]; then
        failed=$(tr '}' '\n' < "$jobs_json" \
            | grep '"conclusion":"failure"' \
            | sed -n 's/.*"name":"\([^"]*\)".*/\1/p' \
            | paste -sd ',' - \
            | sed 's/,/, /g')
    fi
fi
[ -n "$failed" ] || failed="CI"

context="pg_wal_pressure / CI"
description="$failed failed"
printf '{"state":"failure","context":"%s","description":"%s"}\n' "$context" "$description" > "$body"

code=$(curl -sS --max-time 20 --config "$config" -o "$response" -w '%{http_code}' \
    -X POST \
    -H 'Content-Type: application/json' \
    --data @"$body" \
    "$api/repos/$repo/statuses/$sha" 2>/dev/null || true)

case "$code" in
    200|201) echo "commit status: posted failure for $failed" ;;
    401|403|404) echo "commit status: job token cannot post status for $failed ($code); skipping" ;;
    *) echo "commit status: unexpected HTTP $code for $failed; skipping" ;;
esac
exit 0
