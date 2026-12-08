# Tailbox protocol, version 1

The contract between `tailboxd` and every client. Base path `/tailbox/v1`, JSON over plain HTTP/1.1 (WireGuard already encrypts the tailnet). Where this file and the code disagree, fix whichever is wrong in the same change.

## Conventions

- Every call except `GET /hello` (which then returns no roots) and `POST /devices` carries `Authorization: Bearer <device token>`.
- Errors are the status plus `{"error": {"code", "message", "hint"?, "conflictPath"?, "offset"?, "incarnation"?, "current"?}}`. `code` is snake_case and is what clients branch on; `message` names what failed and the cause; `hint` the next step.
- Replies carry `Tailbox-Protocol: 1` and `Cache-Control: no-store`. Unknown JSON fields are ignored in both directions.
- A path is `a/b/c`: relative to the root, no leading or trailing slash, no empty, `.` or `..` component, no NUL, components at most 255 bytes, nothing named `.tailbox` at the top or starting `.tailbox-part-`. The empty string is the root. Names are compared by their UTF-8 bytes, so a precomposed and a decomposed `é` are two files.
- Peers outside loopback, `100.64.0.0/10` and `fd7a:115c:a1e0::/48` are dropped when they connect. A request with an `Origin` header, `Sec-Fetch-Site: cross-site`, or a `Host` that is not an IP, a single label, `localhost`, the machine's own name, or under `.ts.net`/`.local`/`.lan`/`.home.arpa`/`.internal` (or a configured `hosts` entry) is answered `403 browser_refused`.

## Entries and versions

```
Entry { path, kind: file|directory|symlink, size, mtimeNs, mode, seq, deleted?, symlinkTarget?, sha256?, mountpoint? }
```

`seq` is the root's version counter at the moment the entry last changed; it rises by one per changed row and is never reused. It is the `ETag` of a file (`"<seq>"`) and the `base` of a write. A directory changes only when it appears, disappears or changes mode, not when a child does. `sha256` is present only while the file still has the size and mtime it was hashed at. `mountpoint` marks a directory on another file system; it is listed but never entered.

Names that are not valid UTF-8, names hidden by the root's ignore rules, sockets, FIFOs and devices are neither listed nor addressable. Anything the daemon cannot examine (permission denied) is skipped and counted in `skipped`; it is never reported as deleted.

## Routes

| Route | Reply |
| --- | --- |
| `GET /hello` | `Hello { protocolVersion, machine, os, serverTimeMs, roots }` |
| `POST /devices` `{code, name}` | `{deviceId, token, machine}`; `403 invalid_code`, `429 throttled` after 5 wrong codes in a minute |
| `GET /roots` | `[RootInfo { id, name, incarnation, head, state, detail?, skipped, scannedAt? }]` |
| `GET /roots/:root/changes?since=&limit=` | `ChangePage { head, incarnation, more, complete, changes }` |
| `GET /roots/:root/list?path=` | `{path, entries}` (fresh: the directory is rescanned first) |
| `GET /roots/:root/stat?path=` | `Entry` (fresh) |
| `GET\|HEAD /roots/:root/content?path=` | bytes; `ETag`, `Tailbox-Seq`, `Tailbox-Mtime-Ns`, `Tailbox-Mode`, `Accept-Ranges`; one `Range`; `If-Match` gives `412 changed` |
| `PUT /roots/:root/content?path=` | see Uploads |
| `GET /roots/:root/upload?path=&id=` | `{offset}` |
| `GET /roots/:root/hash?path=` | `{sha256, entry}` |
| `POST /roots/:root/ops` `{op: mkdir\|delete\|move, path, to?, base?}` | `Entry` (a tombstone for `delete`) |

`RootInfo.state` is `starting`, `scanning`, `ready`, `unavailable` or `needsConfirmation`. While `scanning`, `list`, `stat` and `content` are exact (they check the file system) but `changes` is partial (`complete: false`); a client that mirrors the feed waits for `ready`.

### The change feed

`since=0` returns every live entry. Otherwise it returns every row, tombstones included, with `seq > since`, ascending, at most `limit` (default 1000, max 5000). `more` says there is another page; the next `since` is the last `seq` returned, or `head` when `more` is false. Send `Tailbox-Incarnation: <uuid>` with each pull; a different value answers `409 incarnation_changed` (the ledger was rebuilt: start over). A `since` above `head` answers `409 cookie_ahead`; a `since` below the oldest kept tombstone (tombstones are kept 7 days, and only the newest 200,000) answers `410 cookie_expired`. Both mean start over from 0.

### Uploads

A file goes up in chunks, each its own `PUT` whose body is that chunk. Headers:

```
Tailbox-Upload:  <id>        lowercase hex and dashes, at most 64; names the part file
Tailbox-Length:  <total>     size of the whole file
Tailbox-Offset:  <n>         where this chunk starts; must equal what the server holds
Tailbox-Base:    <seq>       0 = create, <seq> = replace that version, -1 = replace whatever is there
Tailbox-Mtime-Ns, Tailbox-Mode   applied to the file before it is renamed into place
Tailbox-SHA256:  <hex>       on the last chunk: checked against the part file before the rename
```

The server accumulates chunks in `.tailbox-part-<id>` beside the target; its size on disk is the only progress record. Replies: `202 {offset}` after a partial chunk, `200 Entry` after the last, `409 offset_mismatch {offset}` when the chunk does not start where the file ends (continue from `offset`), `409 upload_busy` if another request is writing the same upload, `409 parent_missing`, `507 insufficient_storage` (checked before the first byte), `422 checksum_mismatch` (the part is discarded).

On the last chunk, under the root's write lock, the server re-reads the target. If `base` is 0 and the name exists, or `base` is a `seq` and the file now has a different one, the part is renamed to `name (conflicted copy from <device> <yyyy-MM-dd HHmmss>).ext` instead, and the reply is `409 conflict {conflictPath, current}`. A deleted target with a non-zero `base` is simply recreated. The result of a finished upload (including a conflict) is remembered for a week by upload id, so a retry of the last chunk after a lost reply answers from the record instead of conflicting with itself.

### Deletes, moves, directories

`delete` renames the item into `.tailbox/trash/<UTC yyyyMMdd-HHmmss>/<path>`; the trash is purged after 30 days. A root with no trash on the item's volume answers `409 trash_unavailable` and deletes nothing. `move` never replaces an existing name (`409 exists`), except for a case-only rename of the same inode. `mkdir` of an existing directory returns it.

## Admin (loopback only)

`Authorization` with the admin token from `<state>/admin.token` (mode 0600), peer address loopback. `POST /admin/invites`, `GET /admin/status`, `DELETE /admin/devices/:id`, `POST /admin/roots/:root/confirm`, `POST /admin/roots/:root/rescan`.

## Root safety

A root holds `.tailbox/root.json` (a marker id). If the marker is missing while the ledger has entries and the root is empty, the root is `unavailable` ("is its volume mounted?"); it is rechecked every 30 s and before every scan step. If the root directory's inode differs from last time, it is `needsConfirmation` until `tailbox confirm <root>`. A different marker than the ledger's resets the ledger and changes the incarnation.
