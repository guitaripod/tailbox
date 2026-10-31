import Foundation
import TailboxCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

private struct PartMeta: Codable {
    var seq: Int64
    var size: Int64
}

extension TailboxClient {
    /// Brings one remote file to `destination`, atomically: the bytes accumulate in a hidden part file beside it
    /// and only a complete file whose version did not move underneath the transfer is renamed into place. A
    /// dropped connection resumes from the bytes already on disk if the file is still the same version.
    public func download(
        root: String, path: String, to destination: URL, verify: Bool = false,
        progress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws -> Entry {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let partURL = directory.appendingPathComponent(".\(destination.lastPathComponent).tailbox-part")
        let metaURL = directory.appendingPathComponent(".\(destination.lastPathComponent).tailbox-part.json")
        var restarts = 0
        var dropped = 0
        while true {
            let entry = try await stat(root: root, path: path)
            guard entry.kind == .file else {
                throw ClientError.local("\(path) on \(peer.name) is a \(entry.kind.rawValue), not a file.")
            }
            let offset = reusablePart(partURL, metaURL, entry: entry)
            try ensureRoom(for: entry.size - offset, in: directory)
            try Self.write(PartMeta(seq: entry.seq, size: entry.size), to: metaURL)
            if offset == 0 { _ = FileManager.default.createFile(atPath: partURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
            guard let handle = FileHandle(forWritingAtPath: partURL.path) else {
                throw ClientError.local("Cannot write \(partURL.path). Check the folder's permissions.")
            }
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            do {
                if offset < entry.size || entry.size == 0 {
                    try await stream(root: root, path: path, entry: entry, from: offset, to: handle, progress: progress)
                }
            } catch let error as ClientError {
                if error.code == "changed" {
                    restarts += 1
                    guard restarts < 4 else { throw ClientError.local("\(path) keeps changing on \(peer.name); try again when it settles.") }
                    try? FileManager.default.removeItem(at: partURL)
                    continue
                }
                if case .transport = error {
                    dropped += 1
                    guard dropped < 6 else { throw error }
                    try await Task.sleep(for: .seconds(min(dropped, 5)))
                    continue
                }
                throw error
            }
            try handle.synchronize()
            let received = (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? 0
            guard received == entry.size else {
                dropped += 1
                guard dropped < 6 else {
                    throw ClientError.transport("\(peer.name) stopped sending \(path) at \(received) of \(entry.size) bytes.")
                }
                continue
            }
            let after = try await stat(root: root, path: path)
            guard after.seq == entry.seq else {
                restarts += 1
                guard restarts < 4 else { throw ClientError.local("\(path) keeps changing on \(peer.name); try again when it settles.") }
                try? FileManager.default.removeItem(at: partURL)
                continue
            }
            if verify { try await verifyChecksum(root: root, path: path, part: partURL) }
            try SafeRoot.setModificationTime(of: handle.fileDescriptor, nanoseconds: entry.mtimeNs, display: partURL.path)
            fchmod(handle.fileDescriptor, mode_t(entry.mode & 0o777))
            guard rename(partURL.path, destination.path) == 0 else {
                throw ClientError.local("Could not move the finished download into \(destination.path): \(String(cString: strerror(errno))).")
            }
            try? FileManager.default.removeItem(at: metaURL)
            return entry
        }
    }

    private func verifyChecksum(root: String, path: String, part: URL) async throws {
        let remote = try await hash(root: root, path: path).sha256
        guard let handle = FileHandle(forReadingAtPath: part.path) else { throw ClientError.local("Cannot reread \(part.path).") }
        defer { try? handle.close() }
        let local = try Hashing.sha256(descriptor: handle.fileDescriptor)
        guard local == remote else {
            try? FileManager.default.removeItem(at: part)
            throw ClientError.local("\(path) arrived damaged (checksums differ), so it was discarded. Run the command again.")
        }
    }

    private func reusablePart(_ part: URL, _ meta: URL, entry: Entry) -> Int64 {
        guard let data = try? Data(contentsOf: meta), let saved = try? JSONDecoder().decode(PartMeta.self, from: data),
              saved.seq == entry.seq, saved.size == entry.size,
              let size = (try? FileManager.default.attributesOfItem(atPath: part.path))?[.size] as? Int64, size <= entry.size
        else {
            try? FileManager.default.removeItem(at: part)
            return 0
        }
        return size
    }

    private func ensureRoom(for bytes: Int64, in directory: URL) throws {
        var info = statvfs()
        guard statvfs(directory.path, &info) == 0 else { return }
        let free = Int64(info.f_bavail) * Int64(info.f_frsize)
        guard free >= bytes + 8 * 1024 * 1024 else {
            throw ClientError.local("This device has \(free / 1_048_576) MiB free and the download needs \(bytes / 1_048_576) MiB. Free some space and retry.")
        }
    }

    private static func write(_ meta: PartMeta, to url: URL) throws {
        try JSONEncoder().encode(meta).write(to: url, options: .atomic)
    }
}
