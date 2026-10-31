import Foundation

public enum EntryKind: String, Codable, Sendable {
    case file
    case directory
    case symlink
}

/// What the file system says about one name, before the ledger has given it a version.
public struct Observed: Sendable, Equatable {
    public var path: RelativePath
    public var kind: EntryKind
    public var size: Int64
    public var mtimeNs: Int64
    public var mode: UInt32
    public var inode: UInt64
    public var symlinkTarget: String?
    public var mountpoint: Bool

    public init(
        path: RelativePath,
        kind: EntryKind,
        size: Int64,
        mtimeNs: Int64,
        mode: UInt32,
        inode: UInt64,
        symlinkTarget: String? = nil,
        mountpoint: Bool = false
    ) {
        self.path = path
        self.kind = kind
        self.size = size
        self.mtimeNs = mtimeNs
        self.mode = mode
        self.inode = inode
        self.symlinkTarget = symlinkTarget
        self.mountpoint = mountpoint
    }

    /// A directory's own mtime moves whenever a child does, so it is left out: a directory changes
    /// only when it appears, disappears or is chmod-ed.
    func differs(from entry: Entry) -> Bool {
        guard entry.alive, kind == entry.kind, mode == entry.mode, mountpoint == entry.mountpoint else { return true }
        switch kind {
        case .directory:
            return false
        case .symlink:
            return symlinkTarget != entry.symlinkTarget
        case .file:
            return size != entry.size || mtimeNs != entry.mtimeNs || inode != entry.inode
        }
    }
}

/// One row of the change feed and of a listing: a path, what it is, and the ledger version at which
/// it last changed. A deleted path stays as a tombstone so a client that was away still hears of it.
public struct Entry: Codable, Sendable, Equatable {
    public var path: String
    public var kind: EntryKind
    public var size: Int64
    public var mtimeNs: Int64
    public var mode: UInt32
    public var seq: Int64
    public var deleted: Bool
    public var symlinkTarget: String?
    public var sha256: String?
    public var mountpoint: Bool
    public var inode: UInt64

    private enum CodingKeys: String, CodingKey {
        case path, kind, size, mtimeNs, mode, seq, deleted, symlinkTarget, sha256, mountpoint
    }

    public init(
        path: String,
        kind: EntryKind,
        size: Int64,
        mtimeNs: Int64,
        mode: UInt32,
        seq: Int64,
        deleted: Bool = false,
        symlinkTarget: String? = nil,
        sha256: String? = nil,
        mountpoint: Bool = false,
        inode: UInt64 = 0
    ) {
        self.path = path
        self.kind = kind
        self.size = size
        self.mtimeNs = mtimeNs
        self.mode = mode
        self.inode = inode
        self.seq = seq
        self.deleted = deleted
        self.symlinkTarget = symlinkTarget
        self.sha256 = sha256
        self.mountpoint = mountpoint
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        kind = try container.decode(EntryKind.self, forKey: .kind)
        size = try container.decode(Int64.self, forKey: .size)
        mtimeNs = try container.decode(Int64.self, forKey: .mtimeNs)
        mode = try container.decode(UInt32.self, forKey: .mode)
        seq = try container.decode(Int64.self, forKey: .seq)
        deleted = try container.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        symlinkTarget = try container.decodeIfPresent(String.self, forKey: .symlinkTarget)
        sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
        mountpoint = try container.decodeIfPresent(Bool.self, forKey: .mountpoint) ?? false
        inode = 0
    }

    public var alive: Bool { !deleted }
}

public struct ChangePage: Codable, Sendable, Equatable {
    public var head: Int64
    public var incarnation: String
    public var more: Bool
    public var complete: Bool
    public var changes: [Entry]

    public init(head: Int64, incarnation: String, more: Bool, complete: Bool = true, changes: [Entry]) {
        self.head = head
        self.incarnation = incarnation
        self.more = more
        self.complete = complete
        self.changes = changes
    }
}

public enum RootState: String, Codable, Sendable {
    case starting
    case scanning
    case ready
    case unavailable
    case needsConfirmation
}

public struct RootInfo: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var incarnation: String
    public var head: Int64
    public var state: RootState
    public var detail: String?
    public var skipped: Int
    public var scannedAt: Int64?

    public init(
        id: String,
        name: String,
        incarnation: String,
        head: Int64,
        state: RootState,
        detail: String? = nil,
        skipped: Int = 0,
        scannedAt: Int64? = nil
    ) {
        self.id = id
        self.name = name
        self.incarnation = incarnation
        self.head = head
        self.state = state
        self.detail = detail
        self.skipped = skipped
        self.scannedAt = scannedAt
    }
}

public struct Hello: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var machine: String
    public var os: String
    public var serverTimeMs: Int64
    public var roots: [RootInfo]

    public init(protocolVersion: Int, machine: String, os: String, serverTimeMs: Int64, roots: [RootInfo]) {
        self.protocolVersion = protocolVersion
        self.machine = machine
        self.os = os
        self.serverTimeMs = serverTimeMs
        self.roots = roots
    }
}

public struct APIError: Codable, Sendable, Error, Equatable {
    public struct Body: Codable, Sendable, Equatable {
        public var code: String
        public var message: String
        public var hint: String?
        public var conflictPath: String?
        public var offset: Int64?
        public var incarnation: String?
        public var current: Entry?

        public init(
            code: String,
            message: String,
            hint: String? = nil,
            conflictPath: String? = nil,
            offset: Int64? = nil,
            incarnation: String? = nil,
            current: Entry? = nil
        ) {
            self.code = code
            self.message = message
            self.hint = hint
            self.conflictPath = conflictPath
            self.offset = offset
            self.incarnation = incarnation
            self.current = current
        }
    }

    public var error: Body

    public init(_ body: Body) {
        self.error = body
    }
}

public enum Protocol {
    public static let version = 1
    public static let basePath = "/tailbox/v1"
    public static let defaultPort = 47380
}
