import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore
import NIOPosix
import TailboxCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

struct ServerContext: RequestContext, RemoteAddressRequestContext {
    var coreContext: CoreRequestContextStorage
    let remoteAddress: SocketAddress?
    var device: Device?

    init(source: ApplicationRequestContextSource) {
        coreContext = .init(source: source)
        remoteAddress = source.channel.remoteAddress
    }
}

extension HTTPField.Name {
    static let tbProtocol = HTTPField.Name(Header.protocolVersion)!
    static let tbSeq = HTTPField.Name(Header.seq)!
    static let tbMtime = HTTPField.Name(Header.mtimeNs)!
    static let tbMode = HTTPField.Name(Header.mode)!
    static let tbUpload = HTTPField.Name(Header.upload)!
    static let tbLength = HTTPField.Name(Header.length)!
    static let tbOffset = HTTPField.Name(Header.offset)!
    static let tbBase = HTTPField.Name(Header.base)!
    static let tbSHA256 = HTTPField.Name(Header.sha256)!
}

/// Everything the routes share: the roots, who may call, and what to call this machine.
final class ServerState: Sendable {
    let machine: String
    let engines: [String: RootEngine]
    let order: [String]
    let security: SecurityStore
    let policy: HostPolicy
    let startedAt = Date()
    let threadPool = NIOThreadPool.singleton

    init(machine: String, engines: [(String, RootEngine)], security: SecurityStore, policy: HostPolicy) {
        self.machine = machine
        self.engines = Dictionary(uniqueKeysWithValues: engines)
        self.order = engines.map(\.0)
        self.security = security
        self.policy = policy
    }

    func engine(_ id: String?) throws -> RootEngine {
        guard let id, let engine = engines[id] else {
            throw APIFailure(.notFound, code: "unknown_root", message: "This machine serves no root called \"\(id ?? "")\".")
        }
        return engine
    }

    func infos() async -> [RootInfo] {
        var infos: [RootInfo] = []
        for id in order { infos.append(await engines[id]!.info()) }
        return infos
    }
}

/// Turns every failure into the JSON error envelope and stamps each reply with the protocol version.
struct EnvelopeMiddleware: RouterMiddleware {
    let policy: HostPolicy
    let logger: Logger

    static func describe(_ error: PathError) -> String {
        switch error {
        case .empty: "The path is empty."
        case .absolute: "Paths are relative to the root; drop the leading slash."
        case .emptyComponent: "The path has an empty part (a doubled or trailing slash)."
        case .dotComponent: "Paths may not contain . or .. parts."
        case .nulByte: "The path contains a NUL byte."
        case .componentTooLong: "A name in the path is longer than 255 bytes."
        case .reserved: "That name is reserved for Tailbox's own bookkeeping."
        }
    }

    func handle(_ request: Request, context: ServerContext, next: (Request, ServerContext) async throws -> Response) async throws -> Response {
        var response: Response
        do {
            if request.headers[.origin] != nil || request.headers[HTTPField.Name("Sec-Fetch-Site")!] == "cross-site" {
                throw APIFailure(.forbidden, code: "browser_refused", message: "Browsers may not talk to this server.")
            }
            guard PeerRange.isAllowed(context.remoteAddress) else {
                throw APIFailure(.forbidden, code: "peer_refused", message: "Only this machine and the tailnet may connect.")
            }
            guard let host = request.head.authority, policy.allows(hostHeader: host) else {
                throw APIFailure(.forbidden, code: "browser_refused", message: "That Host name is not one this server answers to.")
            }
            response = try await next(request, context)
        } catch let failure as APIFailure {
            response = failureResponse(failure)
        } catch let error as EngineError {
            response = failureResponse(APIFailure(error))
        } catch let error as PathError {
            response = failureResponse(APIFailure(.badRequest, code: "invalid_path", message: Self.describe(error)))
        } catch let error as HTTPError {
            response = failureResponse(APIFailure(error.status, code: "http_error", message: error.body ?? error.status.reasonPhrase))
        } catch {
            logger.error("unhandled error on \(request.method) \(request.uri.path): \(error)")
            response = failureResponse(APIFailure(.internalServerError, code: "internal_error", message: "The server failed unexpectedly."))
        }
        response.headers[.tbProtocol] = String(Protocol.version)
        response.headers[.cacheControl] = "no-store"
        return response
    }
}

struct AuthMiddleware: RouterMiddleware {
    let state: ServerState
    let adminOnly: Bool

    func handle(_ request: Request, context: ServerContext, next: (Request, ServerContext) async throws -> Response) async throws -> Response {
        guard let header = request.headers[.authorization], header.hasPrefix("Bearer "),
              let device = try state.security.authenticate(token: String(header.dropFirst(7)))
        else {
            throw APIFailure(.unauthorized, code: "unauthorized", message: "This device is not enrolled.", hint: "Enroll with `tailbox join`.")
        }
        if adminOnly {
            guard device.scope == .admin, PeerRange.isLoopback(context.remoteAddress) else {
                throw APIFailure(.forbidden, code: "admin_only", message: "That is only for the CLI on the serving machine.")
            }
        }
        var context = context
        context.device = device
        return try await next(request, context)
    }
}

struct TailboxRoutes {
    static let version = TailboxVersion.current
    static let chunk = 256 * 1024

    let state: ServerState
    let logger: Logger

    func build() -> Router<ServerContext> {
        let router = Router(context: ServerContext.self)
        router.add(middleware: EnvelopeMiddleware(policy: state.policy, logger: logger))
        let base = router.group("tailbox/v1")

        base.get("hello") { request, context in try await hello(request, context) }
        base.post("devices") { request, context in try await enroll(request, context) }

        let secured = base.group().add(middleware: AuthMiddleware(state: state, adminOnly: false))
        secured.get("roots") { _, _ in try jsonResponse(await state.infos()) }
        secured.get("roots/:root/changes") { request, context in try await changes(request, context) }
        secured.get("roots/:root/list") { request, context in try await list(request, context) }
        secured.get("roots/:root/stat") { request, context in try await stat(request, context) }
        secured.get("roots/:root/hash") { request, context in try await hash(request, context) }
        secured.get("roots/:root/upload") { request, context in try await uploadOffset(request, context) }
        secured.get("roots/:root/content") { request, context in try await content(request, context, head: false) }
        secured.head("roots/:root/content") { request, context in try await content(request, context, head: true) }
        secured.put("roots/:root/content") { request, context in try await put(request, context) }
        secured.post("roots/:root/ops") { request, context in try await operate(request, context) }

        let admin = base.group("admin").add(middleware: AuthMiddleware(state: state, adminOnly: true))
        admin.post("invites") { _, _ in
            let invite = try state.security.createInvite()
            return try jsonResponse(InviteReply(code: invite.code, expiresAt: Int64(invite.expiresAt.timeIntervalSince1970 * 1000)))
        }
        admin.get("status") { _, _ in try await status() }
        admin.delete("devices/:id") { _, context in
            let id = context.parameters.get("id") ?? ""
            guard try state.security.revoke(deviceID: id) else {
                throw APIFailure(.notFound, code: "unknown_device", message: "No enrolled device has that id.")
            }
            return Response(status: .noContent)
        }
        admin.post("roots/:root/confirm") { _, context in
            let engine = try state.engine(context.parameters.get("root"))
            await engine.confirmRoot()
            return try jsonResponse(await engine.info())
        }
        admin.post("roots/:root/rescan") { _, context in
            let engine = try state.engine(context.parameters.get("root"))
            await engine.requestFullScan()
            return try jsonResponse(await engine.info())
        }
        return router
    }

    private func target(_ request: Request, _ context: ServerContext, allowRoot: Bool = true) throws -> (RootEngine, RelativePath) {
        let engine = try state.engine(context.parameters.get("root"))
        let raw = request.uri.queryParameters["path"].map(String.init) ?? ""
        return (engine, try RelativePath(validating: raw, allowRoot: allowRoot))
    }

    private func hello(_ request: Request, _ context: ServerContext) async throws -> Response {
        var roots: [RootInfo] = []
        if let header = request.headers[.authorization], header.hasPrefix("Bearer "),
           try state.security.authenticate(token: String(header.dropFirst(7))) != nil {
            roots = await state.infos()
        }
        #if canImport(Darwin)
        let platform = "macos"
        #else
        let platform = "linux"
        #endif
        return try jsonResponse(Hello(
            protocolVersion: Protocol.version, machine: state.machine, os: platform,
            serverTimeMs: Int64(Date().timeIntervalSince1970 * 1000), roots: roots
        ))
    }

    private func enroll(_ request: Request, _ context: ServerContext) async throws -> Response {
        let body = try await request.decode(as: EnrollRequest.self, context: context)
        do {
            let result = try state.security.redeem(code: body.code, deviceName: body.name)
            logger.info("enrolled device \(result.device.name) (\(result.device.id))")
            return try jsonResponse(EnrollReply(deviceId: result.device.id, token: result.token, machine: state.machine))
        } catch SecurityError.invalidCode {
            throw APIFailure(.forbidden, code: "invalid_code", message: "That code is wrong or has expired.", hint: "Make a new one with `tailbox invite` on the serving machine.")
        } catch SecurityError.throttled(let seconds) {
            var response = failureResponse(APIFailure(.tooManyRequests, code: "throttled", message: "Too many wrong codes.", hint: "Wait \(seconds) seconds."))
            response.headers[.retryAfter] = String(seconds)
            return response
        }
    }

    private func status() async throws -> Response {
        let devices = try state.security.devices().map {
            DeviceInfo(id: $0.id, name: $0.name, createdAt: $0.createdAt, lastSeen: $0.lastSeen)
        }
        return try jsonResponse(StatusReply(
            machine: state.machine, version: Self.version, pid: getpid(),
            startedAt: Int64(state.startedAt.timeIntervalSince1970 * 1000), roots: await state.infos(), devices: devices
        ))
    }

    private func changes(_ request: Request, _ context: ServerContext) async throws -> Response {
        let engine = try state.engine(context.parameters.get("root"))
        let since = request.uri.queryParameters["since"].flatMap { Int64($0) } ?? 0
        let limit = request.uri.queryParameters["limit"].flatMap { Int($0) } ?? 1000
        if let sent = request.headers[HTTPField.Name("Tailbox-Incarnation")!] {
            let current = await engine.info().incarnation
            if sent != current {
                throw APIFailure(.conflict, body: .init(
                    code: "incarnation_changed", message: "This root was rebuilt since you last pulled.",
                    hint: "Start over from 0.", incarnation: current
                ))
            }
        }
        return try jsonResponse(try await engine.changes(since: since, limit: limit))
    }

    private func list(_ request: Request, _ context: ServerContext) async throws -> Response {
        let (engine, path) = try target(request, context)
        return try jsonResponse(ListReply(path: path.string, entries: try await engine.list(path)))
    }

    private func stat(_ request: Request, _ context: ServerContext) async throws -> Response {
        let (engine, path) = try target(request, context)
        return try jsonResponse(try await engine.stat(path))
    }

    private func uploadOffset(_ request: Request, _ context: ServerContext) async throws -> Response {
        let (engine, path) = try target(request, context, allowRoot: false)
        let id = request.uri.queryParameters["id"].map(String.init) ?? ""
        return try jsonResponse(OffsetReply(offset: try await engine.uploadOffset(path: path, id: id)))
    }

    private func hash(_ request: Request, _ context: ServerContext) async throws -> Response {
        let (engine, path) = try target(request, context, allowRoot: false)
        for _ in 0..<3 {
            let handle = try await engine.openForRead(path)
            if let cached = handle.entry.sha256 { return try jsonResponse(HashReply(sha256: cached, entry: handle.entry)) }
            let descriptor = handle.descriptor
            let size = handle.size
            let digest = try await state.threadPool.runIfActive {
                try Hashing.sha256(descriptor: descriptor, count: size)
            }
            let after = try await engine.stat(path)
            if after.seq == handle.entry.seq {
                await engine.recordHash(digest, for: after)
                var entry = after
                entry.sha256 = digest
                return try jsonResponse(HashReply(sha256: digest, entry: entry))
            }
        }
        throw EngineError.changing
    }

    private func content(_ request: Request, _ context: ServerContext, head: Bool) async throws -> Response {
        let (engine, path) = try target(request, context, allowRoot: false)
        let handle = try await engine.openForRead(path)
        let entry = handle.entry
        let etag = "\"\(entry.seq)\""
        if let match = request.headers[.ifMatch], match != "*", !match.split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == etag }) {
            throw APIFailure(.preconditionFailed, body: .init(
                code: "changed", message: "The file changed since you last saw it.", hint: "Fetch it again.", current: entry
            ))
        }
        let size = handle.size
        var start: Int64 = 0
        var end = size - 1
        var status = HTTPResponse.Status.ok
        if let range = request.headers[.range] {
            guard let parsed = Self.parseRange(range, size: size) else {
                var response = failureResponse(APIFailure(.rangeNotSatisfiable, code: "bad_range", message: "That byte range does not fit a file of \(size) bytes."))
                response.headers[.contentRange] = "bytes */\(size)"
                return response
            }
            (start, end) = parsed
            status = .partialContent
        }
        let length = size == 0 ? 0 : end - start + 1
        var headers = HTTPFields()
        headers[.acceptRanges] = "bytes"
        headers[.eTag] = etag
        headers[.contentType] = "application/octet-stream"
        headers[.contentLength] = String(length)
        headers[.tbSeq] = String(entry.seq)
        headers[.tbMtime] = String(entry.mtimeNs)
        headers[.tbMode] = String(entry.mode)
        if status == .partialContent { headers[.contentRange] = "bytes \(start)-\(end)/\(size)" }
        if head { return Response(status: status, headers: headers) }
        let pool = state.threadPool
        let first = start
        return Response(status: status, headers: headers, body: .init(contentLength: Int(length)) { writer in
            var position = first
            var remaining = length
            while remaining > 0 {
                let want = Int(min(remaining, Int64(Self.chunk)))
                let descriptor = handle.descriptor
                let offset = position
                let buffer = try await pool.runIfActive { try Self.readChunk(descriptor: descriptor, offset: offset, count: want) }
                guard buffer.readableBytes > 0 else { throw EngineError.changing }
                try await writer.write(buffer)
                position += Int64(buffer.readableBytes)
                remaining -= Int64(buffer.readableBytes)
            }
            try await writer.finish(nil)
            withExtendedLifetime(handle) {}
        })
    }

    static func parseRange(_ header: String, size: Int64) -> (Int64, Int64)? {
        guard header.hasPrefix("bytes="), !header.contains(",") else { return nil }
        let spec = header.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard spec.count == 2, size > 0 else { return nil }
        if spec[0].isEmpty {
            guard let suffix = Int64(spec[1]), suffix > 0 else { return nil }
            return (max(0, size - suffix), size - 1)
        }
        guard let first = Int64(spec[0]), first < size else { return nil }
        if spec[1].isEmpty { return (first, size - 1) }
        guard let last = Int64(spec[1]), last >= first else { return nil }
        return (first, min(last, size - 1))
    }

    static func readChunk(descriptor: Int32, offset: Int64, count: Int) throws -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: count)
        try buffer.writeWithUnsafeMutableBytes(minimumWritableBytes: count) { raw in
            while true {
                let got = pread(descriptor, raw.baseAddress, count, off_t(offset))
                if got < 0 {
                    if errno == EINTR { continue }
                    throw EngineError.from(FSError(.read, errno, ""))
                }
                return got
            }
        }
        return buffer
    }

    private func put(_ request: Request, _ context: ServerContext) async throws -> Response {
        let (engine, path) = try target(request, context, allowRoot: false)
        let headers = request.headers
        guard let id = headers[.tbUpload], let length = headers[.tbLength].flatMap({ Int64($0) }) else {
            throw EngineError.badRequest("Tailbox-Upload and Tailbox-Length are required")
        }
        let offset = headers[.tbOffset].flatMap { Int64($0) } ?? 0
        let commit = CommitRequest(
            base: headers[.tbBase].flatMap { Int64($0) } ?? 0,
            mtimeNs: headers[.tbMtime].flatMap { Int64($0) },
            mode: headers[.tbMode].flatMap { UInt32($0) },
            device: context.device?.name ?? "device"
        )
        let session: UploadSession
        switch try await engine.beginUpload(path: path, id: id, length: length, offset: offset) {
        case .completed(let entry, let conflictPath):
            if let conflictPath {
                throw APIFailure(.conflict, body: .init(
                    code: "conflict", message: "The file changed since you last saw it.", hint: "Your version was kept beside it.",
                    conflictPath: conflictPath, current: entry
                ))
            }
            return try jsonResponse(entry)
        case .session(let started):
            session = started
        }
        let pool = state.threadPool
        do {
            for try await buffer in request.body {
                try await pool.runIfActive {
                    try buffer.withUnsafeReadableBytes { try session.append($0) }
                }
            }
        } catch {
            await engine.abandonUpload(session)
            throw error
        }
        if session.size == session.length, let expected = headers[.tbSHA256]?.lowercased() {
            let actual: String
            do {
                actual = try await pool.runIfActive { try session.digest() }
            } catch {
                await engine.abandonUpload(session)
                throw error
            }
            guard actual == expected else {
                await engine.abandonUpload(session, deletePart: true)
                throw EngineError.checksumMismatch
            }
        }
        switch try await engine.finishUpload(session, commit: commit) {
        case .partial(let received):
            return try jsonResponse(OffsetReply(offset: received), status: .accepted)
        case .committed(let entry):
            return try jsonResponse(entry)
        case .conflicted(let current, let conflictPath, _):
            throw APIFailure(.conflict, body: .init(
                code: "conflict", message: "The file changed since you last saw it.", hint: "Your version was kept beside it.",
                conflictPath: conflictPath, current: current
            ))
        }
    }

    private func operate(_ request: Request, _ context: ServerContext) async throws -> Response {
        let engine = try state.engine(context.parameters.get("root"))
        let body = try await request.decode(as: OpRequest.self, context: context)
        let path = try RelativePath(validating: body.path, allowRoot: false)
        switch body.op {
        case "mkdir":
            return try jsonResponse(try await engine.makeDirectory(path))
        case "delete":
            return try jsonResponse(try await engine.moveToTrash(path, base: body.base))
        case "move":
            guard let to = body.to else { throw EngineError.badRequest("move needs a destination") }
            return try jsonResponse(try await engine.move(from: path, to: RelativePath(validating: to, allowRoot: false), base: body.base))
        default:
            throw EngineError.badRequest("unknown operation \"\(body.op)\"")
        }
    }
}
