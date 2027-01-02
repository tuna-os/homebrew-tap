#!/usr/bin/env bash
# Fixed-seed fuzz run of scripts/validate-tap.sh's URL classifier; see
# fuzz-validate-tap.mjs. Usage: bash tests/fuzz-validate-tap.sh [seed] [cases]
set -euo pipefail
exec node "$(dirname "${BASH_SOURCE[0]}")/fuzz-validate-tap.mjs" "$@"
