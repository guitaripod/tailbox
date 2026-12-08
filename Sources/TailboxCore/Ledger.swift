import Foundation
import GRDB

public enum LedgerError: Error, Equatable, Sendable {
    case cookieExpired(floor: Int64)
    case cookieAhead(head: Int64)
}

public enum LedgerChange: Sendable {
    case seen(Observed)
    case gone(RelativePath)
}

/// The origin's record of a root: one row per name that exists or recently existed, each stamped with
/// the version (`seq`) at which it last changed. Versions rise by one per changed row and never repeat,
/// so a client's cookie is simply the last `seq` it has seen.
///
/// The ledger is a cache of the file system, not a source of truth: it can be thrown away and rebuilt by a
/// scan. Throwing it away changes the `incarnation`, which tells every client to start over.
public final class Ledger: Sendable {
    private let pool: DatabasePool

    /// How long a deletion stays in the change feed. A client away for longer starts over from 0.
    public static let tombstoneRetention: TimeInterval = 7 * 24 * 3600

    /// The most tombstones kept whatever their age. Build trees and test bundles retire millions of names a
    /// week; past this many, the oldest go first and a client behind them starts over from 0.
    public static let tombstoneLimit = 200_000

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.busyMode = .timeout(10)
        configuration.prepareDatabase { database in
            try database.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        try Self.migrator.migrate(pool)
        self.pool = pool
    }

    /// Hands the pages pruning freed back to the disk. A ledger made before incremental vacuum was switched on
    /// keeps every page it ever grew to, so the first time it is rebuilt once, which costs one copy of the
    /// live rows; after that only the free pages move.
    private func reclaimFreePages() throws {
        try pool.barrierWriteWithoutTransaction { database in
            if try Int.fetchOne(database, sql: "PRAGMA auto_vacuum") == 2 {
                try database.execute(sql: "PRAGMA incremental_vacuum")
            } else {
                try database.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
                try database.execute(sql: "VACUUM")
            }
            try database.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    /// Ties the ledger to the root it describes. A different marker means the ledger belongs to some other
    /// tree (a restored backup, a reformatted disk), so every row is dropped and the incarnation changes,
    /// which sends each client back to a full pull.
    public func adopt(markerID: String, rootID: String) throws {
        let existing = try pool.read { try Self.value("marker", in: $0) }
        guard existing != markerID else { return }
        try pool.write { database in
            try database.execute(sql: "DELETE FROM entry")
            try database.execute(sql: "DELETE FROM meta")
            try database.execute(sql: "DELETE FROM upload_done")
            for (key, value) in [
                ("marker", markerID), ("incarnation", UUID().uuidString.lowercased()), ("head", "0"),
                ("floor", "0"), ("root", rootID),
            ] {
                try database.execute(sql: "INSERT INTO meta (key, value) VALUES (?, ?)", arguments: [key, value])
            }
        }
    }

    public func incarnation() throws -> String {
        try pool.read { try Self.value("incarnation", in: $0) ?? "" }
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { database in
            try database.execute(sql: """
                CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
                CREATE TABLE entry (
                    parent TEXT NOT NULL,
                    name TEXT NOT NULL,
                    kind INTEGER NOT NULL,
                    size INTEGER NOT NULL,
                    mtime_ns INTEGER NOT NULL,
                    mode INTEGER NOT NULL,
                    inode INTEGER NOT NULL,
                    symlink_target TEXT,
                    mountpoint INTEGER NOT NULL DEFAULT 0,
                    sha256 TEXT,
                    hash_size INTEGER,
                    hash_mtime_ns INTEGER,
                    seq INTEGER NOT NULL,
                    alive INTEGER NOT NULL,
                    deleted_at INTEGER,
                    PRIMARY KEY (parent, name)
                ) WITHOUT ROWID;
                CREATE UNIQUE INDEX entry_seq ON entry (seq);
                CREATE TABLE upload_done (
                    id TEXT PRIMARY KEY,
                    path TEXT NOT NULL,
                    seq INTEGER NOT NULL,
                    conflict_path TEXT,
                    created_at INTEGER NOT NULL
                ) WITHOUT ROWID;
                """)
        }
        migrator.registerMigration("v2-tombstone-index") { database in
            try database.execute(sql: "CREATE INDEX entry_tombstone ON entry (seq) WHERE alive = 0")
        }
        return migrator
    }

    private static let columns = """
        parent, name, kind, size, mtime_ns, mode, inode, symlink_target, mountpoint,
        CASE WHEN hash_size = size AND hash_mtime_ns = mtime_ns THEN sha256 END AS sha256, seq, alive
        """

    private static func kindCode(_ kind: EntryKind) -> Int {
        switch kind {
        case .file: 0
        case .directory: 1
        case .symlink: 2
        }
    }

    private static func kind(code: Int) -> EntryKind {
        switch code {
        case 1: .directory
        case 2: .symlink
        default: .file
        }
    }

    private static func entry(from row: Row) -> Entry {
        let parent: String = row["parent"]
        let name: String = row["name"]
        return Entry(
            path: parent.isEmpty ? name : parent + "/" + name,
            kind: kind(code: row["kind"]),
            size: row["size"],
            mtimeNs: row["mtime_ns"],
            mode: UInt32(truncatingIfNeeded: row["mode"] as Int64),
            seq: row["seq"],
            deleted: (row["alive"] as Int64) == 0,
            symlinkTarget: row["symlink_target"],
            sha256: row["sha256"],
            mountpoint: (row["mountpoint"] as Int64) != 0,
            inode: UInt64(bitPattern: row["inode"])
        )
    }

    private static func value(_ key: String, in database: Database) throws -> String? {
        try String.fetchOne(database, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key])
    }

    private static func parentAndName(_ path: RelativePath) -> (String, String)? {
        guard let name = path.name else { return nil }
        return (path.parent?.string ?? "", name)
    }

    public func meta(_ key: String) throws -> String? {
        try pool.read { try Self.value(key, in: $0) }
    }

    public func setMeta(_ key: String, _ value: String) throws {
        try pool.write { database in
            try database.execute(
                sql: "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                arguments: [key, value]
            )
        }
    }

    public func head() throws -> Int64 {
        try pool.read { Int64(try Self.value("head", in: $0) ?? "0") ?? 0 }
    }

    public func entry(at path: RelativePath) throws -> Entry? {
        guard let (parent, name) = Self.parentAndName(path) else { return nil }
        return try pool.read { database in
            try Row.fetchOne(
                database,
                sql: "SELECT \(Self.columns) FROM entry WHERE parent = ? AND name = ?",
                arguments: [parent, name]
            ).map(Self.entry(from:))
        }
    }

    public func children(of directory: RelativePath, includeDeleted: Bool = false) throws -> [Entry] {
        try pool.read { database in
            try Row.fetchAll(
                database,
                sql: "SELECT \(Self.columns) FROM entry WHERE parent = ? \(includeDeleted ? "" : "AND alive = 1") ORDER BY name",
                arguments: [directory.string]
            ).map(Self.entry(from:))
        }
    }

    public func directories() throws -> [String] {
        try pool.read { database in
            try Row.fetchAll(
                database,
                sql: "SELECT parent, name FROM entry WHERE alive = 1 AND kind = 1 AND mountpoint = 0 ORDER BY parent, name"
            ).map { row in
                let parent: String = row["parent"]
                let name: String = row["name"]
                return parent.isEmpty ? name : parent + "/" + name
            }
        }
    }

    public func liveCount() throws -> Int {
        try pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM entry WHERE alive = 1") ?? 0 }
    }

    /// How many live rows a `gone` would retire, so a scan can refuse a deletion of half the root before
    /// it applies any of it.
    public func liveDescendantCount(of path: RelativePath) throws -> Int {
        try pool.read { database in
            let prefix = path.string
            return try Int.fetchOne(
                database,
                sql: "SELECT COUNT(*) FROM entry WHERE alive = 1 AND (parent = ? OR (parent >= ? AND parent < ?))",
                arguments: [prefix, prefix + "/", prefix + "0"]
            ) ?? 0
        }
    }

    public func changes(since: Int64, limit: Int) throws -> ChangePage {
        try pool.read { database in
            let head = Int64(try Self.value("head", in: database) ?? "0") ?? 0
            let floor = Int64(try Self.value("floor", in: database) ?? "0") ?? 0
            let incarnation = try Self.value("incarnation", in: database) ?? ""
            if since > head { throw LedgerError.cookieAhead(head: head) }
            if since != 0, since < floor { throw LedgerError.cookieExpired(floor: floor) }
            let rows = try Row.fetchAll(
                database,
                sql: """
                    SELECT \(Self.columns) FROM entry WHERE seq > ? \(since == 0 ? "AND alive = 1" : "")
                    ORDER BY seq LIMIT ?
                    """,
                arguments: [since, limit + 1]
            )
            let page = rows.prefix(limit).map(Self.entry(from:))
            return ChangePage(head: head, incarnation: incarnation, more: rows.count > limit, changes: Array(page))
        }
    }

    /// Applies what a scan or a write observed, in one transaction. A row only gets a new version when
    /// it actually differs, so rescanning an unchanged tree writes nothing. Returns the rows that changed.
    @discardableResult
    public func apply(_ changes: [LedgerChange], now: Date = Date()) throws -> [Entry] {
        guard !changes.isEmpty else { return [] }
        return try pool.write { database in
            var head = Int64(try Self.value("head", in: database) ?? "0") ?? 0
            var changed: [Entry] = []
            let stamp = Int64(now.timeIntervalSince1970 * 1000)
            for change in changes {
                switch change {
                case .seen(let observed):
                    guard let (parent, name) = Self.parentAndName(observed.path) else { continue }
                    let existing = try Row.fetchOne(
                        database,
                        sql: "SELECT \(Self.columns) FROM entry WHERE parent = ? AND name = ?",
                        arguments: [parent, name]
                    ).map(Self.entry(from:))
                    if let existing, !observed.differs(from: existing) { continue }
                    head += 1
                    try database.execute(
                        sql: """
                            INSERT INTO entry (parent, name, kind, size, mtime_ns, mode, inode, symlink_target, mountpoint, seq, alive)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
                            ON CONFLICT(parent, name) DO UPDATE SET
                                kind = excluded.kind, size = excluded.size, mtime_ns = excluded.mtime_ns,
                                mode = excluded.mode, inode = excluded.inode, symlink_target = excluded.symlink_target,
                                mountpoint = excluded.mountpoint, seq = excluded.seq, alive = 1, deleted_at = NULL
                            """,
                        arguments: [
                            parent, name, Self.kindCode(observed.kind), observed.size, observed.mtimeNs,
                            Int64(observed.mode), Int64(bitPattern: observed.inode), observed.symlinkTarget,
                            observed.mountpoint ? 1 : 0, head,
                        ]
                    )
                    var entry = Entry(
                        path: observed.path.string, kind: observed.kind, size: observed.size,
                        mtimeNs: observed.mtimeNs, mode: observed.mode, seq: head,
                        symlinkTarget: observed.symlinkTarget, mountpoint: observed.mountpoint,
                        inode: observed.inode
                    )
                    entry.sha256 = nil
                    changed.append(entry)
                case .gone(let path):
                    guard let (parent, name) = Self.parentAndName(path) else { continue }
                    let prefix = path.string
                    let rows = try Row.fetchAll(
                        database,
                        sql: """
                            SELECT \(Self.columns) FROM entry WHERE alive = 1 AND
                                ((parent = ? AND name = ?) OR parent = ? OR (parent >= ? AND parent < ?))
                            ORDER BY parent, name
                            """,
                        arguments: [parent, name, prefix, prefix + "/", prefix + "0"]
                    ).map(Self.entry(from:))
                    for var entry in rows {
                        head += 1
                        let (rowParent, rowName) = Self.split(entry.path)
                        try database.execute(
                            sql: "UPDATE entry SET alive = 0, seq = ?, deleted_at = ? WHERE parent = ? AND name = ?",
                            arguments: [head, stamp, rowParent, rowName]
                        )
                        entry.deleted = true
                        entry.seq = head
                        changed.append(entry)
                    }
                }
            }
            try database.execute(
                sql: "INSERT INTO meta (key, value) VALUES ('head', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                arguments: [String(head)]
            )
            return changed
        }
    }

    private static func split(_ path: String) -> (String, String) {
        guard let slash = path.lastIndex(of: "/") else { return ("", path) }
        return (String(path[..<slash]), String(path[path.index(after: slash)...]))
    }

    /// Remembers the digest of a file as it was at `size` and `mtimeNs`; the digest is only reported while
    /// the row still has that size and mtime.
    public func recordHash(_ sha256: String, for path: RelativePath, size: Int64, mtimeNs: Int64) throws {
        guard let (parent, name) = Self.parentAndName(path) else { return }
        try pool.write { database in
            try database.execute(
                sql: "UPDATE entry SET sha256 = ?, hash_size = ?, hash_mtime_ns = ? WHERE parent = ? AND name = ? AND alive = 1",
                arguments: [sha256, size, mtimeNs, parent, name]
            )
        }
    }

    /// Forgets tombstones older than `tombstoneRetention`, and beyond the newest `tombstoneLimit` whatever their
    /// age, then raises the floor past them. Tombstones get their `seq` when they are made, so `seq` order is
    /// deletion order and both cuts are one range of the tombstone index. Deletes in batches so a scan or a
    /// write never waits long for the ledger, then returns the freed pages to the disk.
    public func pruneTombstones(now: Date = Date(), limit: Int = Ledger.tombstoneLimit, batch: Int = 50_000) throws -> Int {
        let cutoff = Int64((now.timeIntervalSince1970 - Self.tombstoneRetention) * 1000)
        let bound: Int64? = try pool.read { database in
            let aged = try Int64.fetchOne(
                database,
                sql: "SELECT MAX(seq) FROM entry WHERE alive = 0 AND deleted_at < ?",
                arguments: [cutoff]
            )
            let crowded = try Int64.fetchOne(
                database,
                sql: "SELECT seq FROM entry WHERE alive = 0 ORDER BY seq DESC LIMIT 1 OFFSET ?",
                arguments: [limit]
            )
            return [aged, crowded].compactMap { $0 }.max()
        }
        guard let bound else {
            try reclaimFreePages()
            return 0
        }
        var removed = 0
        while true {
            let count = try pool.write { database -> Int in
                try database.execute(
                    sql: """
                        DELETE FROM entry WHERE alive = 0 AND seq IN
                            (SELECT seq FROM entry WHERE alive = 0 AND seq <= ? ORDER BY seq LIMIT ?)
                        """,
                    arguments: [bound, batch]
                )
                let count = database.changesCount
                let floor = Int64(try Self.value("floor", in: database) ?? "0") ?? 0
                try database.execute(
                    sql: "INSERT INTO meta (key, value) VALUES ('floor', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    arguments: [String(max(floor, bound))]
                )
                return count
            }
            removed += count
            if count < batch { break }
        }
        try reclaimFreePages()
        return removed
    }

    /// Pages the ledger holds and how many of them are free, for tests and `status`.
    public func pageCounts() throws -> (total: Int, free: Int) {
        try pool.read { database in
            (try Int.fetchOne(database, sql: "PRAGMA page_count") ?? 0, try Int.fetchOne(database, sql: "PRAGMA freelist_count") ?? 0)
        }
    }

    public func completedUpload(_ id: String) throws -> (path: String, seq: Int64, conflictPath: String?)? {
        try pool.read { database in
            try Row.fetchOne(
                database, sql: "SELECT path, seq, conflict_path FROM upload_done WHERE id = ?", arguments: [id]
            ).map { ($0["path"], $0["seq"], $0["conflict_path"]) }
        }
    }

    public func recordCompletedUpload(
        _ id: String, path: String, seq: Int64, conflictPath: String?, now: Date = Date()
    ) throws {
        try pool.write { database in
            try database.execute(
                sql: "INSERT OR REPLACE INTO upload_done (id, path, seq, conflict_path, created_at) VALUES (?, ?, ?, ?, ?)",
                arguments: [id, path, seq, conflictPath, Int64(now.timeIntervalSince1970)]
            )
            try database.execute(
                sql: "DELETE FROM upload_done WHERE created_at < ?",
                arguments: [Int64(now.timeIntervalSince1970) - 7 * 24 * 3600]
            )
        }
    }
}
