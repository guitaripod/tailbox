import Foundation

public struct EnrollRequest: Codable, Sendable {
    public var code: String
    public var name: String

    public init(code: String, name: String) {
        self.code = code
        self.name = name
    }
}

public struct EnrollReply: Codable, Sendable {
    public var deviceId: String
    public var token: String
    public var machine: String

    public init(deviceId: String, token: String, machine: String) {
        self.deviceId = deviceId
        self.token = token
        self.machine = machine
    }
}

public struct ListReply: Codable, Sendable {
    public var path: String
    public var entries: [Entry]

    public init(path: String, entries: [Entry]) {
        self.path = path
        self.entries = entries
    }
}

public struct OpRequest: Codable, Sendable {
    public var op: String
    public var path: String
    public var to: String?
    public var base: Int64?

    public init(op: String, path: String, to: String? = nil, base: Int64? = nil) {
        self.op = op
        self.path = path
        self.to = to
        self.base = base
    }
}

public struct HashReply: Codable, Sendable {
    public var sha256: String
    public var entry: Entry

    public init(sha256: String, entry: Entry) {
        self.sha256 = sha256
        self.entry = entry
    }
}

public struct OffsetReply: Codable, Sendable {
    public var offset: Int64

    public init(offset: Int64) {
        self.offset = offset
    }
}

public struct InviteReply: Codable, Sendable {
    public var code: String
    public var expiresAt: Int64

    public init(code: String, expiresAt: Int64) {
        self.code = code
        self.expiresAt = expiresAt
    }
}

public struct DeviceInfo: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var createdAt: Int64
    public var lastSeen: Int64?

    public init(id: String, name: String, createdAt: Int64, lastSeen: Int64?) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.lastSeen = lastSeen
    }
}

public struct StatusReply: Codable, Sendable {
    public var machine: String
    public var version: String
    public var pid: Int32
    public var startedAt: Int64
    public var roots: [RootInfo]
    public var devices: [DeviceInfo]

    public init(machine: String, version: String, pid: Int32, startedAt: Int64, roots: [RootInfo], devices: [DeviceInfo]) {
        self.machine = machine
        self.version = version
        self.pid = pid
        self.startedAt = startedAt
        self.roots = roots
        self.devices = devices
    }
}

public enum Header {
    public static let protocolVersion = "Tailbox-Protocol"
    public static let seq = "Tailbox-Seq"
    public static let mtimeNs = "Tailbox-Mtime-Ns"
    public static let mode = "Tailbox-Mode"
    public static let kind = "Tailbox-Kind"
    public static let upload = "Tailbox-Upload"
    public static let length = "Tailbox-Length"
    public static let offset = "Tailbox-Offset"
    public static let base = "Tailbox-Base"
    public static let sha256 = "Tailbox-SHA256"
}
