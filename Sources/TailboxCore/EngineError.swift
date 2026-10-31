import Foundation

/// Why a root refused or failed an operation, in terms the wire protocol can name.
public enum EngineError: Error, Sendable, Equatable {
    case unavailable(String)
    case needsConfirmation(String)
    case notFound
    case notADirectory
    case isDirectory
    case notAFile
    case exists
    case parentMissing
    case busy
    case conflict(current: Entry?, conflictPath: String?)
    case offsetMismatch(Int64)
    case badRequest(String)
    case denied
    case noSpace
    case changing
    case trashUnavailable
    case checksumMismatch
    case cookieExpired(floor: Int64)
    case cookieAhead(head: Int64)
    case io(FSError)

    public static func from(_ error: FSError) -> EngineError {
        if error.isNotFound { return .notFound }
        if error.isDenied { return .denied }
        if error.isNoSpace { return .noSpace }
        if error.isLoop { return .notFound }
        if error.code == EISDIR { return .isDirectory }
        if error.code == ENAMETOOLONG { return .badRequest("name too long") }
        return .io(error)
    }
}
