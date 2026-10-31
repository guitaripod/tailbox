import AsyncHTTPClient
import Foundation
import NIOCore

@testable import TailboxClient
@testable import TailboxCore
@testable import TailboxServer

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A real daemon on a loopback port with a throwaway root, driven by the real client.
final class Harness: @unchecked Sendable {
    let base: URL
    let root: URL
    let paths: TailboxPaths
    let port: Int
    let http: HTTPClient
    private var task: Task<Void, Never>?

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("tailbox-e2e-\(UUID().uuidString)")
        root = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        paths = TailboxPaths(
            config: base.appendingPathComponent("config"), state: base.appendingPathComponent("state"),
            logs: base.appendingPathComponent("logs")
        )
        port = Self.freePort()
        http = TailboxClient.makeHTTPClient()
    }

    static func freePort() -> Int {
        #if canImport(Darwin)
        let streamType = SOCK_STREAM
        #else
        let streamType = Int32(SOCK_STREAM.rawValue)
        #endif
        let descriptor = socket(AF_INET, streamType, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        address.sin_port = 0
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    func write(_ relative: String, _ text: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: false, encoding: .utf8)
    }

    func start() async throws {
        let config = DaemonConfig(machine: "testbox", port: port, roots: [RootConfig(id: "home", name: "test", path: root.path)])
        try config.write(to: paths.configFile)
        let daemon = Daemon(paths: paths, config: config)
        task = Task { try? await daemon.run() }
        for _ in 0..<400 {
            if let admin = try? TailboxClient.local(paths: paths, http: http),
               let status = try? await admin.status(), status.roots.first?.state == .ready { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ClientError.local("daemon did not come up")
    }

    func admin() throws -> TailboxClient {
        try TailboxClient.local(paths: paths, http: http)
    }

    func enrolled(as name: String = "laptop") async throws -> TailboxClient {
        let invite = try await admin().invite()
        let peer = try await TailboxClient.enroll(name: "box", host: "127.0.0.1:\(port)", code: invite.code, deviceName: name, http: http)
        return TailboxClient(peer: peer, http: http)
    }

    func stop() async {
        task?.cancel()
        try? await Task.sleep(for: .milliseconds(100))
        try? await http.shutdown()
        try? FileManager.default.removeItem(at: base)
    }
}
