import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import TailboxCore

extension HTTPResponse.Status {
    static var insufficientStorage: Self { .init(code: 507, reasonPhrase: "Insufficient Storage") }
}

/// A refusal with a status and the wire body clients read.
struct APIFailure: Error {
    var status: HTTPResponse.Status
    var body: APIError.Body

    init(_ status: HTTPResponse.Status, code: String, message: String, hint: String? = nil) {
        self.status = status
        self.body = .init(code: code, message: message, hint: hint)
    }

    init(_ status: HTTPResponse.Status, body: APIError.Body) {
        self.status = status
        self.body = body
    }

    init(_ error: EngineError) {
        switch error {
        case .unavailable(let reason):
            self.init(.serviceUnavailable, code: "root_unavailable", message: "This root is not available: \(reason).", hint: "It resumes by itself once the cause is fixed.")
        case .needsConfirmation(let reason):
            self.init(.serviceUnavailable, code: "needs_confirmation", message: "This root needs confirmation: \(reason).", hint: "Run `tailbox confirm` on the machine that serves it.")
        case .notFound:
            self.init(.notFound, code: "not_found", message: "Nothing is at that path.")
        case .notADirectory:
            self.init(.badRequest, code: "not_a_directory", message: "That path is not a directory.")
        case .isDirectory:
            self.init(.badRequest, code: "is_a_directory", message: "That path is a directory.")
        case .notAFile:
            self.init(.badRequest, code: "not_a_file", message: "That path is not a regular file.")
        case .exists:
            self.init(.conflict, code: "exists", message: "Something already has that name.")
        case .parentMissing:
            self.init(.conflict, code: "parent_missing", message: "The folder that should hold it does not exist.", hint: "Create the folder first.")
        case .busy:
            self.init(.conflict, code: "upload_busy", message: "Another request is already writing this upload.", hint: "Wait for it, then ask for the offset again.")
        case .conflict(let current, let conflictPath):
            self.init(.conflict, body: .init(
                code: "conflict", message: "The file changed since you last saw it.",
                hint: conflictPath == nil ? "Fetch the current version and try again." : "Your version was kept beside it.",
                conflictPath: conflictPath, current: current
            ))
        case .offsetMismatch(let offset):
            self.init(.conflict, body: .init(
                code: "offset_mismatch", message: "The upload holds \(offset) bytes, not the offset you sent.",
                hint: "Continue from the offset in this reply.", offset: offset
            ))
        case .badRequest(let message):
            self.init(.badRequest, code: "bad_request", message: message)
        case .denied:
            self.init(.forbidden, code: "permission_denied", message: "This machine's user may not do that to the file.")
        case .noSpace:
            self.init(.insufficientStorage, code: "insufficient_storage", message: "There is not enough free space on the serving machine.", hint: "Free some space there, then retry.")
        case .changing:
            self.init(.conflict, code: "file_changing", message: "The file changed while it was being read.", hint: "Retry once it stops changing.")
        case .trashUnavailable:
            self.init(.conflict, code: "trash_unavailable", message: "The file lives on a volume with no trash, so it was not deleted.")
        case .checksumMismatch:
            self.init(.unprocessableContent, code: "checksum_mismatch", message: "The bytes that arrived do not match their checksum, so the upload was discarded.", hint: "Retry the upload.")
        case .cookieExpired(let floor):
            self.init(.gone, code: "cookie_expired", message: "Your position in the change feed is older than the machine remembers (\(floor)).", hint: "Start over from 0.")
        case .cookieAhead(let head):
            self.init(.conflict, code: "cookie_ahead", message: "Your position is ahead of this machine's (\(head)).", hint: "The machine was reset; start over from 0.")
        case .io(let error):
            self.init(.internalServerError, code: "io_error", message: "The serving machine failed to \(error.operation.rawValue) \(error.path): \(String(cString: strerror(error.code))).")
        }
    }
}

extension JSONEncoder {
    static let wire: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }()
}

func jsonResponse<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok, headers: HTTPFields = [:]) throws -> Response {
    let data = try JSONEncoder.wire.encode(value)
    var fields = headers
    fields[.contentType] = "application/json"
    fields[.contentLength] = String(data.count)
    return Response(status: status, headers: fields, body: .init(byteBuffer: ByteBuffer(data: data)))
}

func failureResponse(_ failure: APIFailure) -> Response {
    let data = (try? JSONEncoder.wire.encode(APIError(failure.body))) ?? Data()
    var headers = HTTPFields()
    headers[.contentType] = "application/json"
    headers[.contentLength] = String(data.count)
    return Response(status: failure.status, headers: headers, body: .init(byteBuffer: ByteBuffer(data: data)))
}
