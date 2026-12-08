import Crypto
import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

public enum Hashing {
    public static let chunkBytes = 1 << 20

    /// SHA-256 of `count` bytes of `descriptor` from `offset`, read with `pread` so the descriptor's own
    /// position is never touched. A short read means the file shrank underneath the caller.
    public static func sha256(descriptor: Int32, offset: Int64 = 0, count: Int64? = nil) throws -> String {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: chunkBytes)
        var position = offset
        var remaining = count
        while true {
            let want = min(buffer.count, Int(remaining ?? Int64(buffer.count)))
            if want == 0 { break }
            let got = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, want, off_t(position)) }
            if got < 0 {
                if errno == EINTR { continue }
                throw FSError(.read, errno, "")
            }
            if got == 0 {
                if remaining != nil, remaining! > 0 { throw FSError(.read, EIO, "file shrank while hashing") }
                break
            }
            hasher.update(data: buffer[0..<got])
            position += Int64(got)
            if let left = remaining { remaining = left - Int64(got) }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Runs blocking work on a dispatch thread so it never occupies one of the cooperative pool's. Work nobody is
/// waiting on (the background scan) passes `.utility`, which macOS keeps on the efficiency cores.
public func offload<T: Sendable>(
    qos: DispatchQoS.QoSClass = .userInitiated, _ work: @escaping @Sendable () throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: qos).async {
            continuation.resume(with: Result { try work() })
        }
    }
}
