import Crypto
import Foundation
import GRDB

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

public struct Device: Sendable, Equatable {
    public enum Scope: String, Sendable { case device, admin }

    public var id: String
    public var name: String
    public var scope: Scope
    public var createdAt: Int64
    public var lastSeen: Int64?
}

public enum SecurityError: Error, Equatable, Sendable {
    case invalidCode
    case throttled(retryAfter: Int)
}

/// Who may talk to this machine: devices that enrolled with a one-time code, and the local admin token the
/// CLI on this machine reads from a 0600 file. Only SHA-256 hashes of tokens and codes are stored.
public final class SecurityStore: Sendable {
    private let queue: DatabaseQueue
    private let failures = LockedBox<[Date]>([])

    public static let inviteLifetime: TimeInterval = 10 * 60
    private static let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.busyMode = .timeout(10)
        queue = try DatabaseQueue(path: url.path, configuration: configuration)
        try queue.write { database in
            try database.execute(sql: """
                CREATE TABLE IF NOT EXISTS device (
                    id TEXT PRIMARY KEY, name TEXT NOT NULL, token_hash BLOB NOT NULL UNIQUE, scope TEXT NOT NULL,
                    created_at INTEGER NOT NULL, last_seen INTEGER
                );
                CREATE TABLE IF NOT EXISTS invite (code_hash BLOB PRIMARY KEY, expires_at INTEGER NOT NULL);
                """)
        }
        chmod(url.path, 0o600)
    }

    static func hash(_ text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }

    static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func normalized(code: String) -> String {
        code.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    public func createInvite(now: Date = Date()) throws -> (code: String, expiresAt: Date) {
        var generator = SystemRandomNumberGenerator()
        let characters = (0..<8).map { _ in Self.alphabet[Int.random(in: 0..<Self.alphabet.count, using: &generator)] }
        let raw = String(characters)
        let expires = now.addingTimeInterval(Self.inviteLifetime)
        try queue.write { database in
            try database.execute(sql: "DELETE FROM invite WHERE expires_at < ?", arguments: [Int64(now.timeIntervalSince1970)])
            try database.execute(
                sql: "INSERT INTO invite (code_hash, expires_at) VALUES (?, ?)",
                arguments: [Self.hash(raw), Int64(expires.timeIntervalSince1970)]
            )
        }
        return (String(raw.prefix(4)) + "-" + String(raw.suffix(4)), expires)
    }

    /// Five wrong codes in a minute lock redemption for a minute, which keeps eight characters of
    /// entropy safe from guessing over the network.
    public func redeem(code: String, deviceName: String, now: Date = Date()) throws -> (device: Device, token: String) {
        let recent = failures.withLock { list -> [Date] in
            list.removeAll { now.timeIntervalSince($0) > 60 }
            return list
        }
        if recent.count >= 5, let oldest = recent.first {
            throw SecurityError.throttled(retryAfter: max(1, 60 - Int(now.timeIntervalSince(oldest))))
        }
        let hashed = Self.hash(Self.normalized(code: code))
        let token = Self.randomToken()
        let device = Device(
            id: UUID().uuidString.lowercased(), name: Self.cleanName(deviceName), scope: .device,
            createdAt: Int64(now.timeIntervalSince1970), lastSeen: nil
        )
        let accepted = try queue.write { database -> Bool in
            guard let expires = try Int64.fetchOne(
                database, sql: "SELECT expires_at FROM invite WHERE code_hash = ?", arguments: [hashed]
            ) else { return false }
            try database.execute(sql: "DELETE FROM invite WHERE code_hash = ?", arguments: [hashed])
            guard expires >= Int64(now.timeIntervalSince1970) else { return false }
            try database.execute(
                sql: "INSERT INTO device (id, name, token_hash, scope, created_at) VALUES (?, ?, ?, 'device', ?)",
                arguments: [device.id, device.name, Self.hash(token), device.createdAt]
            )
            return true
        }
        guard accepted else {
            failures.withLock { $0.append(now) }
            throw SecurityError.invalidCode
        }
        return (device, token)
    }

    static func cleanName(_ name: String) -> String {
        let cleaned = String(name.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F && $0 != "/" }.prefix(60))
        return cleaned.trimmingCharacters(in: .whitespaces).isEmpty ? "device" : cleaned
    }

    public func authenticate(token: String, now: Date = Date()) throws -> Device? {
        let hashed = Self.hash(token)
        return try queue.write { database in
            guard let row = try Row.fetchOne(
                database,
                sql: "SELECT id, name, scope, created_at, last_seen FROM device WHERE token_hash = ?",
                arguments: [hashed]
            ) else { return nil }
            let id: String = row["id"]
            let stamp = Int64(now.timeIntervalSince1970)
            let previous: Int64? = row["last_seen"]
            if previous == nil || stamp - previous! >= 60 {
                try? database.execute(sql: "UPDATE device SET last_seen = ? WHERE id = ?", arguments: [stamp, id])
            }
            return Device(
                id: id, name: row["name"], scope: Device.Scope(rawValue: row["scope"]) ?? .device,
                createdAt: row["created_at"], lastSeen: stamp
            )
        }
    }

    public func devices() throws -> [Device] {
        try queue.read { database in
            try Row.fetchAll(
                database, sql: "SELECT id, name, scope, created_at, last_seen FROM device WHERE scope = 'device' ORDER BY created_at"
            ).map {
                Device(id: $0["id"], name: $0["name"], scope: .device, createdAt: $0["created_at"], lastSeen: $0["last_seen"])
            }
        }
    }

    @discardableResult
    public func revoke(deviceID: String) throws -> Bool {
        try queue.write { database in
            try database.execute(sql: "DELETE FROM device WHERE id = ? AND scope = 'device'", arguments: [deviceID])
            return database.changesCount > 0
        }
    }

    /// Reads the local admin token, minting it on first use. The file is the only credential the CLI on this
    /// machine needs, and it never leaves the machine: admin routes also demand a loopback peer.
    public func ensureAdminToken(at file: URL) throws -> String {
        let token: String
        if let existing = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count >= 40 {
            token = existing
        } else {
            token = Self.randomToken()
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard FileManager.default.createFile(
                atPath: file.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]
            ) else { throw ConfigError.invalid("could not write \(file.path)") }
        }
        let hashed = Self.hash(token)
        try queue.write { database in
            try database.execute(sql: "DELETE FROM device WHERE scope = 'admin' AND token_hash != ?", arguments: [hashed])
            try database.execute(
                sql: """
                    INSERT OR IGNORE INTO device (id, name, token_hash, scope, created_at)
                    VALUES ('admin', 'admin', ?, 'admin', ?)
                    """,
                arguments: [hashed, Int64(Date().timeIntervalSince1970)]
            )
        }
        return token
    }
}

public final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    public init(_ value: Value) {
        self.value = value
    }

    public func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
