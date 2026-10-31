#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

host="${TAILBOX_MAC_HOST:-macbook}"
remote="${TAILBOX_MAC_DIR:-Dev/swift/Tailbox}"

ssh "$host" "mkdir -p '$remote'"
rsync -a --delete --exclude .build --exclude .swiftpm --exclude .git ./ "$host:$remote/"
ssh "$host" "cd '$remote' && bash scripts/install-mac.sh"
