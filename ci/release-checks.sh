#!/usr/bin/env bash
# ci/release-checks.sh <major>: the Stage 4 release checks for one PostgreSQL major. The recorded
# defects run from ci/in-container.sh (defects/majors).
set -euo pipefail
cd "$(dirname "$0")/.."
major=${1:?usage: release-checks.sh <major>}
./scripts/bench-overhead.sh --force --repeat=3
./scripts/check-upgrade.sh
./scripts/check-uninstall.sh
