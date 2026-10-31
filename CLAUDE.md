# Tailbox

Dropbox-shaped file access over Tailscale for Linux and macOS, native Swift. One daemon per machine (`tailboxd`) serves its roots; the `tailbox` CLI is the first client. Design and wire contract: `docs/PROTOCOL.md`.

## Layout
- `Sources/TailboxCore`: toolkit-free engine. `SafeRoot` (fd-relative, `O_NOFOLLOW` file ops), `Ledger` (GRDB, per-root versions and tombstones), `Reconciler` (one directory against the ledger), `RootEngine` (+`Writes`: uploads, trash, move), `SecurityStore`, wire types.
- `Sources/TailboxServer`: Hummingbird routes, peer gate, watchers (inotify on Linux, FSEvents on macOS), `Daemon`.
- `Sources/TailboxClient`: AsyncHTTPClient client, resumable download and upload, peer book.
- `Sources/tailboxd`, `Sources/tailbox`: executables.

## Rules that break things
- Every file operation goes through `SafeRoot` and `*at` calls on directory descriptors. Never build a path string and `open` it, never follow a link.
- The ledger is a cache of the file system. It never decides that something was deleted from a read it could not complete: an unreadable name is skipped and counted, not retired.
- A scan step and a write commit are one actor-isolated run with no suspension point inside. Do not add an `await` between refreshing a ledger row and acting on it.
- A directory descriptor must be freshly opened (`openat(root, ".")`), never `dup`ed: dups share the directory offset and a second listing comes back empty.
- Anything that can block for long (hashing, big reads, writes of request bodies) runs on `NIOThreadPool` or `offload`, never on the cooperative pool or an event loop.
- Names are compared by UTF-8 bytes (`RelativePath`), never by Swift `String` equality.
- Paths from the wire go through `RelativePath(validating:)` before anything else.
- Wire changes land in `docs/PROTOCOL.md` in the same commit; fields are added, never renamed.

## Build, test, ship
- `swift test` runs everything, including end-to-end tests against a real daemon on a loopback port. Set `TMPDIR` to a scratch directory.
- Linux: `scripts/install-linux.sh` builds release, installs to `~/.local/bin`, restarts `tailboxd.service` and prints the new version and pid. Mac: `scripts/deploy-mac.sh` from Linux (rsync to `macbook`, then `install-mac.sh`). A change is not done until the installed daemon reports it.
- `scripts/soak.sh` is the stability gate for the engine: randomised operations from several workers plus out-of-band edits, then the change feed is replayed and compared with the disk.
- Never run a development daemon against the real config: use `TAILBOX_HOME=<scratch dir>` and a spare `--port`.
- Never `pkill -f tailboxd` from a Bash call whose own command line contains the name; kill the PID `tailbox status` prints.

## Conventions
- Swift 6 language mode, strict concurrency. No comments or file headers; `///` on anything that needs explaining. Logging through swift-log, never `print` in the daemon.
- Errors name what failed, the cause and the next step.
