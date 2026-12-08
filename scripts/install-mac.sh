#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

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

firewall=/usr/libexec/ApplicationFirewall/socketfilterfw
if sudo -n true 2>/dev/null; then
    sudo -n "$firewall" --add "$bin/tailboxd" >/dev/null
    sudo -n "$firewall" --unblockapp "$bin/tailboxd" >/dev/null
else
    echo "note: allow incoming connections for $bin/tailboxd when macOS asks, or run:" >&2
    echo "  sudo $firewall --add $bin/tailboxd && sudo $firewall --unblockapp $bin/tailboxd" >&2
fi

label="com.guitaripod.tailbox"
legacy="cc.midgarcorp.tailbox"
agents="$HOME/Library/LaunchAgents"
install -d "$agents" "$HOME/Library/Logs/Tailbox"
domain="gui/$(id -u)"
launchctl bootout "$domain/$legacy" 2>/dev/null || true
rm -f "$agents/$legacy.plist"
sed "s|__HOME__|$HOME|g" packaging/$label.plist > "$agents/$label.plist"
launchctl bootout "$domain/$label" 2>/dev/null || true
for _ in $(seq 1 30); do
    launchctl print "$domain/$label" >/dev/null 2>&1 || break
    sleep 0.3
done
for attempt in 1 2 3 4 5; do
    launchctl bootstrap "$domain" "$agents/$label.plist" && break
    [ "$attempt" = 5 ] && exit 1
    sleep 1
done
launchctl kickstart -k "$domain/$label"

want="$("$bin/tailboxd" --version)"
for _ in $(seq 1 60); do
    if status="$("$bin/tailbox" status 2>/dev/null)"; then
        echo "$status"
        echo "installed tailboxd $want"
        exit 0
    fi
    sleep 0.5
done
echo "tailboxd $want was installed but did not answer; see ~/Library/Logs/Tailbox/" >&2
exit 1
