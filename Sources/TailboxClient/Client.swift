import AsyncHTTPClient
import Crypto
import Foundation
import NIOCore
import NIOPosix
import NIOFoundationCompat
import NIOHTTP1
import TailboxCore

public enum ClientError: Error, CustomStringConvertible, Sendable {
    case remote(status: Int, body: APIError.Body)
    case transport(String)
    case local(String)

    public var description: String {
        switch self {
        case .remote(_, let body):
            body.hint.map { "\(body.message) \($0)" } ?? body.message
        case .transport(let message), .local(let message):
            message
        }
    }

    public var code: String? {
        if case .remote(_, let body) = self { return body.code }
        return nil
    }

    public var body: APIError.Body? {
        if case .remote(_, let body) = self { return body }
        return nil
    }
}

public struct TransferProgress: Sendable {
    public var done: Int64
    public var total: Int64
}

/// One enrolled peer, seen from this device. Every call is a plain HTTP request; there is no session to lose.
public final class TailboxClient: Sendable {
    public let peer: Peer
    private let http: HTTPClient
    private let decoder = JSONDecoder()
    public static let uploadChunk = 8 * 1024 * 1024

    public init(peer: Peer, http: HTTPClient) {
        self.peer = peer
        self.http = http
    }

    public static func makeHTTPClient() -> HTTPClient {
        var configuration = HTTPClient.Configuration()
        configuration.timeout = .init(connect: .seconds(8), read: .seconds(60))
        configuration.redirectConfiguration = .disallow
        return HTTPClient(eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton), configuration: configuration)
    }

    static func encode(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    func url(_ route: String, _ query: [(String, String)] = []) -> String {
        var text = peer.baseURL + "/" + route
        if !query.isEmpty { text += "?" + query.map { "\($0.0)=\(Self.encode($0.1))" }.joined(separator: "&") }
        return text
    }

    func request(_ method: HTTPMethod, _ url: String, headers: [(String, String)] = [], body: ByteBuffer? = nil) -> HTTPClientRequest {
        var request = HTTPClientRequest(url: url)
        request.method = method
        request.headers.add(name: "Authorization", value: "Bearer \(peer.token)")
        for (name, value) in headers { request.headers.add(name: name, value: value) }
        if let body { request.body = .bytes(body) }
        return request
    }

    func send(_ request: HTTPClientRequest, timeout: TimeAmount = .seconds(60)) async throws -> HTTPClientResponse {
        do {
            return try await http.execute(request, timeout: timeout)
        } catch {
            throw ClientError.transport(
                "Could not reach \(peer.name) at \(peer.authority): \(Self.reason(error)). Is tailboxd running there, and is Tailscale up? `tailbox doctor \(peer.name)` checks."
            )
        }
    }

    static func reason(_ error: Error) -> String {
        let text = String(describing: error)
        if text.contains("connectTimeout") || text.contains("deadlineExceeded") { return "timed out" }
        if text.contains("connection refused") || text.contains("connectionRefused") { return "connection refused" }
        if text.contains("readTimeout") { return "the connection went quiet" }
        return text
    }

    func failure(_ response: HTTPClientResponse) async -> ClientError {
        let status = Int(response.status.code)
        let buffer = try? await response.body.collect(upTo: 1 << 20)
        if let buffer, let data = buffer.getData(at: 0, length: buffer.readableBytes),
           let error = try? decoder.decode(APIError.self, from: data) {
            return .remote(status: status, body: error.error)
        }
        return .remote(status: status, body: .init(code: "http_\(status)", message: "The peer answered \(status) \(response.status.reasonPhrase)."))
    }

    func json<T: Decodable & Sendable>(_ type: T.Type, _ request: HTTPClientRequest, attempts: Int = 3) async throws -> T {
        var lastError: Error = ClientError.local("no attempt made")
        for attempt in 0..<attempts {
            do {
                let response = try await send(request)
                guard response.status.code < 300 else { throw await failure(response) }
                let buffer = try await response.body.collect(upTo: 64 << 20)
                guard let data = buffer.getData(at: 0, length: buffer.readableBytes) else { throw ClientError.local("Empty reply from \(peer.name).") }
                do {
                    return try decoder.decode(T.self, from: data)
                } catch {
                    throw ClientError.local("\(peer.name) sent a reply this version cannot read (\(error)). Update both ends.")
                }
            } catch let error as ClientError {
                guard case .transport = error, attempt + 1 < attempts else { throw error }
                lastError = error
                try await Task.sleep(for: .milliseconds(300 * (attempt + 1)))
            }
        }
        throw lastError
    }

    // MARK: Reads

    public func hello() async throws -> Hello {
        try await json(Hello.self, request(.GET, url("hello")))
    }

    public func roots() async throws -> [RootInfo] {
        try await json([RootInfo].self, request(.GET, url("roots")))
    }

    public func list(root: String, path: String) async throws -> [Entry] {
        try await json(ListReply.self, request(.GET, url("roots/\(root)/list", [("path", path)]))).entries
    }

    public func stat(root: String, path: String) async throws -> Entry {
        try await json(Entry.self, request(.GET, url("roots/\(root)/stat", [("path", path)])))
    }

    public func hash(root: String, path: String) async throws -> HashReply {
        let request = request(.GET, url("roots/\(root)/hash", [("path", path)]))
        return try await json(HashReply.self, request)
    }

    public func changes(root: String, since: Int64, limit: Int = 1000, incarnation: String? = nil) async throws -> ChangePage {
        var headers: [(String, String)] = []
        if let incarnation { headers.append(("Tailbox-Incarnation", incarnation)) }
        return try await json(
            ChangePage.self,
            request(.GET, url("roots/\(root)/changes", [("since", String(since)), ("limit", String(limit))]), headers: headers)
        )
    }

    // MARK: Namespace

    func operate(root: String, _ operation: OpRequest) async throws -> Entry {
        let data = try JSONEncoder().encode(operation)
        let request = request(.POST, url("roots/\(root)/ops"), headers: [("Content-Type", "application/json")], body: ByteBuffer(data: data))
        return try await json(Entry.self, request, attempts: 1)
    }

    public func makeDirectory(root: String, path: String) async throws -> Entry {
        try await operate(root: root, OpRequest(op: "mkdir", path: path))
    }

    public func delete(root: String, path: String, base: Int64? = nil) async throws -> Entry {
        try await operate(root: root, OpRequest(op: "delete", path: path, base: base))
    }

    public func move(root: String, from: String, to: String, base: Int64? = nil) async throws -> Entry {
        try await operate(root: root, OpRequest(op: "move", path: from, to: to, base: base))
    }

    // MARK: Streaming a file out

    /// Writes the remote file's bytes to `output`, resuming from `offset` when the peer still holds the same
    /// version. Returns the entry the bytes belong to.
    func stream(
        root: String, path: String, entry: Entry, from offset: Int64, to handle: FileHandle,
        progress: (@Sendable (TransferProgress) -> Void)?
    ) async throws {
        var headers = [("If-Match", "\"\(entry.seq)\"")]
        if offset > 0 { headers.append(("Range", "bytes=\(offset)-")) }
        let response = try await send(request(.GET, url("roots/\(root)/content", [("path", path)]), headers: headers), timeout: .seconds(30))
        guard response.status.code == 200 || response.status.code == 206 else { throw await failure(response) }
        var written = offset
        do {
            for try await buffer in response.body {
                try handle.write(contentsOf: Data(buffer: buffer))
                written += Int64(buffer.readableBytes)
                progress?(TransferProgress(done: written, total: entry.size))
            }
        } catch let error as ClientError {
            throw error
        } catch let error as NSError where error.domain == NSCocoaErrorDomain {
            throw ClientError.local(Self.describeWriteFailure(error))
        } catch {
            throw ClientError.transport("The connection to \(peer.name) dropped at \(written) of \(entry.size) bytes: \(Self.reason(error)).")
        }
    }

    static func describeWriteFailure(_ error: NSError) -> String {
        if error.code == NSFileWriteOutOfSpaceError { return "This device is out of space. Free some and retry; the partial download is kept." }
        return "Could not write the download: \(error.localizedDescription)"
    }

    // MARK: Uploading a file in

    func uploadOffset(root: String, path: String, id: String) async throws -> Int64 {
        try await json(OffsetReply.self, request(.GET, url("roots/\(root)/upload", [("path", path), ("id", id)]))).offset
    }

    static func uploadID(root: String, path: String, local: URL, size: Int64, mtimeNs: Int64) -> String {
        let digest = SHA256.hash(data: Data("\(root)\u{0}\(path)\u{0}\(local.path)\u{0}\(size)\u{0}\(mtimeNs)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Sends a local file in chunks of 8 MiB. The id derives from the file and destination, so a rerun after a
    /// crash or a dropped connection asks the peer how much it holds and continues from there. A `base` of 0
    /// means "create", a seq means "replace that version", -1 means "replace whatever is there".
    public func upload(
        root: String, local: URL, to path: String, base: Int64,
        progress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws -> Entry {
        let facts = try LocalFile.inspect(local)
        let id = Self.uploadID(root: root, path: path, local: local, size: facts.size, mtimeNs: facts.mtimeNs)
        guard let reader = FileHandle(forReadingAtPath: local.path) else { throw ClientError.local("Cannot open \(local.path).") }
        defer { try? reader.close() }
        var failures = 0
        while true {
            var offset: Int64
            do {
                offset = try await uploadOffset(root: root, path: path, id: id)
            } catch let error as ClientError where error.code == "not_found" || error.code == "parent_missing" {
                throw error
            }
            if offset > facts.size { offset = 0 }
            var hasher = SHA256()
            if offset > 0 { try LocalFile.hashPrefix(reader, length: offset, into: &hasher) }
            try reader.seek(toOffset: UInt64(offset))
            var position = offset
            do {
                repeat {
                    let want = Int(min(Int64(Self.uploadChunk), facts.size - position))
                    let chunk = want > 0 ? (try reader.read(upToCount: want) ?? Data()) : Data()
                    guard chunk.count == want else { throw ClientError.local("\(local.lastPathComponent) shrank while it was being sent.") }
                    hasher.update(data: chunk)
                    let last = position + Int64(chunk.count) == facts.size
                    if last { try LocalFile.ensureUnchanged(local, since: facts) }
                    var headers = [
                        (Header.upload, id), (Header.length, String(facts.size)), (Header.offset, String(position)),
                        (Header.base, String(base)), (Header.mtimeNs, String(facts.mtimeNs)), (Header.mode, String(facts.mode & 0o777)),
                        ("Content-Type", "application/octet-stream"),
                    ]
                    if last { headers.append((Header.sha256, hasher.finalize().map { String(format: "%02x", $0) }.joined())) }
                    let response = try await send(
                        request(.PUT, url("roots/\(root)/content", [("path", path)]), headers: headers, body: ByteBuffer(data: chunk)),
                        timeout: .seconds(120)
                    )
                    switch response.status.code {
                    case 200:
                        let buffer = try await response.body.collect(upTo: 1 << 20)
                        progress?(TransferProgress(done: facts.size, total: facts.size))
                        return try decoder.decode(Entry.self, from: Data(buffer: buffer))
                    case 202:
                        _ = try? await response.body.collect(upTo: 1 << 20)
                        position += Int64(chunk.count)
                        progress?(TransferProgress(done: position, total: facts.size))
                    default:
                        throw await failure(response)
                    }
                } while true
            } catch let error as ClientError {
                if error.code == "offset_mismatch" || error.code == "upload_busy" {
                    failures += 1
                    guard failures < 6 else { throw error }
                    try await Task.sleep(for: .milliseconds(400))
                    continue
                }
                if case .transport = error {
                    failures += 1
                    guard failures < 6 else { throw error }
                    try await Task.sleep(for: .seconds(min(failures, 5)))
                    continue
                }
                throw error
            }
        }
    }
}

enum LocalFile {
    struct Facts {
        var size: Int64
        var mtimeNs: Int64
        var mode: UInt32
    }

    static func inspect(_ url: URL) throws -> Facts {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw ClientError.local("Cannot read \(url.path): \(String(cString: strerror(errno))).") }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw ClientError.local("\(url.path) is not a regular file.") }
        return Facts(size: Int64(info.st_size), mtimeNs: nanoseconds(info), mode: UInt32(info.st_mode & 0o7777))
    }

    static func nanoseconds(_ info: stat) -> Int64 {
        #if canImport(Darwin)
        Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        #else
        Int64(info.st_mtim.tv_sec) * 1_000_000_000 + Int64(info.st_mtim.tv_nsec)
        #endif
    }

    static func ensureUnchanged(_ url: URL, since facts: Facts) throws {
        let now = try inspect(url)
        guard now.size == facts.size, now.mtimeNs == facts.mtimeNs else {
            throw ClientError.local("\(url.lastPathComponent) changed while it was being sent, so nothing was committed. Run the command again.")
        }
    }

    static func hashPrefix(_ handle: FileHandle, length: Int64, into hasher: inout SHA256) throws {
        try handle.seek(toOffset: 0)
        var remaining = length
        while remaining > 0 {
            guard let data = try handle.read(upToCount: Int(min(remaining, 4 << 20))), !data.isEmpty else {
                throw ClientError.local("The file shrank while it was being sent.")
            }
            hasher.update(data: data)
            remaining -= Int64(data.count)
        }
    }
}

extension TailboxClient {
    /// Streams a remote file's current bytes to an open handle, for `tailbox cat`.
    public func cat(root: String, path: String, to output: FileHandle) async throws {
        let entry = try await stat(root: root, path: path)
        guard entry.kind == .file else { throw ClientError.local("\(path) on \(peer.name) is a \(entry.kind.rawValue), not a file.") }
        try await stream(root: root, path: path, entry: entry, from: 0, to: output, progress: nil)
    }
}
