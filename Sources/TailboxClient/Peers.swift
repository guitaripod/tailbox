import Foundation
import TailboxCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

public struct Peer: Codable, Sendable, Equatable {
    public var name: String
    public var host: String
    public var token: String
    public var machine: String?
    public var deviceId: String?

    public init(name: String, host: String, token: String, machine: String? = nil, deviceId: String? = nil) {
        self.name = name
        self.host = host
        self.token = token
        self.machine = machine
        self.deviceId = deviceId
    }

    public var authority: String {
        let colons = host.filter { $0 == ":" }.count
        if host.hasPrefix("[") { return host.contains("]:") ? host : "\(host):\(Protocol.defaultPort)" }
        if colons == 1 { return host }
        if colons > 1 { return "[\(host)]:\(Protocol.defaultPort)" }
        return "\(host):\(Protocol.defaultPort)"
    }

    public var baseURL: String {
        "http://\(authority)\(Protocol.basePath)"
    }
}

/// The peers this device has enrolled with. The file holds their bearer tokens, so it is written 0600 and
/// replaced atomically.
public struct PeerBook: Codable, Sendable {
    public var peers: [Peer] = []

    public init(peers: [Peer] = []) {
        self.peers = peers
    }

    public static func load(from url: URL) throws -> PeerBook {
        guard FileManager.default.fileExists(atPath: url.path) else { return PeerBook() }
        return try JSONDecoder().decode(PeerBook.self, from: Data(contentsOf: url))
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".peers-\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: try encoder.encode(self), attributes: [.posixPermissions: 0o600]) else {
            throw ClientError.local("Could not write \(temporary.path).")
        }
        guard rename(temporary.path, url.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: temporary)
            throw ClientError.local("Could not save \(url.path): \(reason).")
        }
    }

    public func peer(named name: String) throws -> Peer {
        guard let peer = peers.first(where: { $0.name == name }) else {
            throw ClientError.local("No peer called \"\(name)\". Enrolled peers: \(peers.map(\.name).joined(separator: ", ")). Add one with `tailbox join`.")
        }
        return peer
    }

    public mutating func upsert(_ peer: Peer) {
        peers.removeAll { $0.name == peer.name }
        peers.append(peer)
    }
}

/// `mac:Dev/notes.md` or `mac~docs:report.pdf`: a peer, optionally a root (default `home`), and a path.
public struct RemoteAddress: Sendable, Equatable {
    public var peer: String
    public var root: String
    public var path: String

    public static func parse(_ text: String) -> RemoteAddress? {
        guard !text.hasPrefix("/"), !text.hasPrefix("."), let colon = text.firstIndex(of: ":") else { return nil }
        let head = text[..<colon]
        let parts = head.split(separator: "~", maxSplits: 1, omittingEmptySubsequences: false)
        guard let peer = parts.first, RootConfig.isValidID(String(peer)) else { return nil }
        let root = parts.count == 2 ? String(parts[1]) : "home"
        guard RootConfig.isValidID(root) else { return nil }
        var path = String(text[text.index(after: colon)...])
        while path.hasPrefix("/") { path.removeFirst() }
        while path.hasSuffix("/") { path.removeLast() }
        return RemoteAddress(peer: String(peer), root: root, path: path)
    }

    public func appending(_ name: String) -> RemoteAddress {
        RemoteAddress(peer: peer, root: root, path: path.isEmpty ? name : path + "/" + name)
    }

    public var name: String { path.split(separator: "/").last.map(String.init) ?? root }
    public var description: String { "\(peer)\(root == "home" ? "" : "~" + root):\(path)" }
}
