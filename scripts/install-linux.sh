#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v swift >/dev/null && [ -f "$HOME/.local/share/swiftly/env.sh" ]; then
    . "$HOME/.local/share/swiftly/env.sh"
fi

for product in tailboxd tailbox; do
    swift build -c release --product "$product"
done
products="$(swift build -c release --show-bin-path)"

bin="$HOME/.local/bin"
install -d "$bin"
for name in tailboxd tailbox; do
    install -m 755 "$products/$name" "$bin/$name.new"
    mv -f "$bin/$name.new" "$bin/$name"
done

"$bin/tailboxd" init

unit="$HOME/.config/systemd/user"
install -d "$unit"
install -m 644 packaging/tailboxd.service "$unit/tailboxd.service"
systemctl --user daemon-reload
systemctl --user enable tailboxd.service
systemctl --user restart tailboxd.service

want="$("$bin/tailboxd" --version)"
for _ in $(seq 1 60); do
    if status="$("$bin/tailbox" status 2>/dev/null)"; then
        echo "$status"
        echo "installed tailboxd $want ($(systemctl --user show -p MainPID --value tailboxd.service) is the new pid)"
        exit 0
    fi
    sleep 0.5
done
echo "tailboxd $want was installed but did not answer; see: journalctl --user -u tailboxd.service" >&2
exit 1
