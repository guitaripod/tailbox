# Tailbox

[![tests](https://github.com/guitaripod/tailbox/actions/workflows/tests.yml/badge.svg)](https://github.com/guitaripod/tailbox/actions/workflows/tests.yml)

Reach the files on your other machines over Tailscale. Each machine runs `tailboxd`, which serves folders you choose (by default your home directory) to the rest of your tailnet. The `tailbox` command lists, copies, edits and deletes files on any enrolled machine, and keeps working across sleeps, dropped connections and half-finished transfers.

Linux and macOS, native Swift, no cloud. Traffic stays on your tailnet; the daemon refuses every address outside it.

## How it works

- **The machine that owns a folder is the authority.** There is no merge and no multi-master sync. A machine keeps a ledger of its own tree (`seq` rises by one per change), clients pull `GET /roots/<id>/changes?since=<seq>`, and every write names the version it was based on.
- **A stale write never loses data.** If the file changed since you last saw it, your version is saved beside it as `name (conflicted copy from <device> <time>).ext` and you are told.
- **Deleting moves to `.tailbox/trash/` for 30 days.** A volume with no trash refuses the delete rather than unlinking.
- **Transfers resume.** Uploads go in 8 MiB chunks into a hidden part file on the serving side and are renamed into place when the SHA-256 matches. Downloads resume with `Range` as long as the file is the same version.
- **An unmounted or replaced root is never read as "everything was deleted".** Each root carries a marker in `.tailbox/`; without it the root stops serving and waits.
- **Safe paths.** Every file operation is done relative to an open directory descriptor with `O_NOFOLLOW`, so a symlink inside a root cannot carry a request outside it.

The wire protocol is in [docs/PROTOCOL.md](docs/PROTOCOL.md).

## Install

```sh
git clone https://github.com/guitaripod/tailbox && cd tailbox
scripts/install-linux.sh        # on a Linux box: builds, installs to ~/.local/bin, starts the systemd user unit
scripts/install-mac.sh          # on the Mac itself: builds, installs, loads the launchd agent
scripts/deploy-mac.sh           # from a Linux box with SSH to the Mac: rsync the tree over, then run install-mac.sh
```

Both installers print the running version when the new daemon answers.

## Use

```sh
tailbox invite                              # on the machine you want to reach: prints a one-time code
tailbox join mac macbook ABCD-EFGH          # on the other one: enrolls, and names the peer "mac"

tailbox ls -l mac:Dev
tailbox get -r mac:Dev/project ./project
tailbox put -r ./notes mac:Documents/
tailbox cat mac:Dev/notes.md
tailbox mv mac:a.txt mac:b.txt
tailbox rm mac:old.txt                      # goes to the trash
tailbox doctor                              # checks every peer
tailbox status                              # what this machine serves, who may reach it
```

`peer:path` addresses the `home` root; `peer~other:path` addresses another configured root.

## Configuration

`tailboxd init` writes the config once and never overwrites it:

- Linux: `~/.config/tailbox/config.json`, state in `~/.local/state/tailbox/`
- macOS: `~/Library/Application Support/Tailbox/`, logs in `~/Library/Logs/Tailbox/`

```json
{
  "machine": "arch",
  "port": 47380,
  "roots": [{ "id": "home", "path": "/home/you", "ignore": ["Games", "target@Cargo.toml"] }]
}
```

An `ignore` rule is a name or glob matched anywhere (`node_modules`, `*.pyc`), a rooted path (`/Library`), or `name@sibling` (`target@Cargo.toml` hides a Rust build folder and nothing else called `target`; the sibling may be a glob, as in `build@*.xcodeproj`). Build output (`node_modules`, `DerivedData`, `*.xcresult`, Xcode, Cargo, SwiftPM and CMake build folders) is hidden by default.

## macOS privacy

macOS asks before a background process reads Desktop, Documents, Downloads and similar folders. Without access those folders are skipped and counted in `tailbox status`, never treated as deleted. To serve them, give `~/.local/bin/tailboxd` Full Disk Access in System Settings, Privacy & Security.

## Security

- **The tailnet is the outer wall.** A connection from any address outside loopback, `100.64.0.0/10` or Tailscale's IPv6 range is closed before a byte of HTTP is read, so a forwarded port or a LAN client cannot reach the daemon. Anything that is on your tailnet still has to enroll.
- **Enrollment is a one-time code.** `tailbox invite` mints an 8-character code that lives 10 minutes and is single-use; the peer trades it for a 256-bit device token. Only SHA-256 hashes of codes and tokens are stored, so the config directory alone cannot be replayed.
- **Admin routes are loopback only.** Reading the admin token out of its 0600 file and calling the API from the machine itself is the only way to administer roots; a peer on the tailnet cannot add or widen one.
- **Paths stay inside a root.** Every operation is `*at()` relative to an open directory descriptor with `O_NOFOLLOW`, and a root that lost its `.tailbox` marker stops serving rather than appearing empty.
- **Not encrypted at rest or in transit by Tailbox itself.** WireGuard already carries the traffic inside the tailnet; if you serve over something other than your tailnet, that is your proxy's job.



## Development

```sh
swift test                      # core, engine, and end-to-end tests against a real daemon
scripts/soak.sh                 # randomised stress run comparing both sides
```

GPL-3.0.
