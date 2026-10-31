import AsyncHTTPClient
import Foundation
import NIOCore
import TailboxCore

extension TailboxClient {
    /// Redeems a one-time code from `tailbox invite` on the serving machine and returns the peer to save.
    public static func enroll(
        name: String, host: String, code: String, deviceName: String, http: HTTPClient
    ) async throws -> Peer {
        let anonymous = Peer(name: name, host: host, token: "")
        let client = TailboxClient(peer: anonymous, http: http)
        let body = try JSONEncoder().encode(EnrollRequest(code: code, name: deviceName))
        let request = client.request(
            .POST, client.url("devices"), headers: [("Content-Type", "application/json")], body: ByteBuffer(data: body)
        )
        let reply = try await client.json(EnrollReply.self, request, attempts: 1)
        return Peer(name: name, host: host, token: reply.token, machine: reply.machine, deviceId: reply.deviceId)
    }

    /// The CLI's own door into the daemon on this machine: loopback and the admin token file.
    public static func local(paths: TailboxPaths, http: HTTPClient) throws -> TailboxClient {
        let port = (try? DaemonConfig.load(from: paths.configFile).listenPort) ?? Protocol.defaultPort
        guard let token = try? String(contentsOf: paths.adminTokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            throw ClientError.local("There is no admin token at \(paths.adminTokenFile.path). Start tailboxd once so it can create it.")
        }
        return TailboxClient(peer: Peer(name: "local", host: "127.0.0.1:\(port)", token: token), http: http)
    }

    public func invite() async throws -> InviteReply {
        try await json(InviteReply.self, request(.POST, url("admin/invites")), attempts: 1)
    }

    public func status() async throws -> StatusReply {
        try await json(StatusReply.self, request(.GET, url("admin/status")))
    }

    public func confirm(root: String) async throws -> RootInfo {
        try await json(RootInfo.self, request(.POST, url("admin/roots/\(root)/confirm")), attempts: 1)
    }

    public func rescan(root: String) async throws -> RootInfo {
        try await json(RootInfo.self, request(.POST, url("admin/roots/\(root)/rescan")), attempts: 1)
    }

    public func revoke(deviceID: String) async throws {
        let response = try await send(request(.DELETE, url("admin/devices/\(deviceID)")))
        guard response.status.code == 204 else { throw await failure(response) }
    }
}
