#!/bin/bash
# Static checks and unit tests: what runs on every commit (DESIGN.md §10).
# Needs shellcheck, bats, minisign and jq.
set -euo pipefail
cd "$(dirname "$0")/.."

mapfile -t scripts < <(git ls-files --cached --others --exclude-standard -- '*.sh' '*.bash' 'bin/*' \
                         | grep -v '^spike/')
echo "shellcheck: ${#scripts[@]} files"
shellcheck -x "${scripts[@]}"
bats tests/unit
