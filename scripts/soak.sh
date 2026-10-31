#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export TAILBOX_SOAK_SECONDS="${1:-300}"
export TMPDIR="${TMPDIR:-$HOME/.cache/tailbox-soak}"
mkdir -p "$TMPDIR"
swift test --filter SoakTests
