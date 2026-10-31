import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A chunked upload in flight: the part file it accumulates in, beside the name it will take. The size on
/// disk is the only record of progress, so a client that lost a response asks the file, not a table.
public final class UploadSession: @unchecked Sendable {
    public let id: String
    public let path: RelativePath
    public let length: Int64
    public private(set) var size: Int64
    let partName: String
    let directory: Int32
    let part: Int32

    init(id: String, path: RelativePath, length: Int64, size: Int64, partName: String, directory: Int32, part: Int32) {
        self.id = id
        self.path = path
        self.length = length
        self.size = size
        self.partName = partName
        self.directory = directory
        self.part = part
    }

    deinit {
        close(part)
        close(directory)
    }

    public func append(_ bytes: UnsafeRawBufferPointer) throws {
        guard size + Int64(bytes.count) <= length else { throw EngineError.badRequest("body is longer than the declared length") }
        var written = 0
        while written < bytes.count {
            let count = pwrite(part, bytes.baseAddress! + written, bytes.count - written, off_t(size + Int64(written)))
            if count < 0 {
                if errno == EINTR { continue }
                throw EngineError.from(FSError(.write, errno, path.string))
            }
            written += count
        }
        size += Int64(bytes.count)
    }

    public func digest() throws -> String {
        do {
            return try Hashing.sha256(descriptor: part, count: size)
        } catch let error as FSError {
            throw EngineError.from(error)
        }
    }

    func discard(using safe: SafeRoot) {
        safe.removeName(in: directory, name: partName, display: path.string)
    }
}

public enum UploadStart: Sendable {
    case session(UploadSession)
    case completed(Entry, conflictPath: String?)
}

public enum UploadOutcome: Sendable {
    case partial(offset: Int64)
    case committed(Entry)
    case conflicted(current: Entry?, conflictPath: String, copy: Entry)
}

public struct CommitRequest: Sendable {
    public var base: Int64
    public var mtimeNs: Int64?
    public var mode: UInt32?
    public var device: String

    public init(base: Int64, mtimeNs: Int64? = nil, mode: UInt32? = nil, device: String) {
        self.base = base
        self.mtimeNs = mtimeNs
        self.mode = mode
        self.device = device
    }
}

extension RootEngine {
    static let spaceReserve: Int64 = 32 * 1024 * 1024

    public static func isValidUploadID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) || $0 == 0x2D
        }
    }

    private func directoryEntry(_ path: RelativePath, _ backend: Backend) async throws -> Entry {
        let entry = try await fresh(path, backend)
        guard entry.kind == .directory else { throw EngineError.notADirectory }
        guard !entry.mountpoint else { throw EngineError.badRequest("the directory is a mount point and is not served") }
        return entry
    }

    private func checkName(_ name: String, in parent: RelativePath, _ backend: Backend) throws {
        let siblings = Set(((try? backend.ledger.children(of: parent)) ?? []).map { Reconciler.lastComponent($0.path) })
        if settings.rules.ignores(name: name, in: parent, siblings: siblings) {
            throw EngineError.badRequest("the name is hidden by the root's ignore rules")
        }
    }

    public func beginUpload(path: RelativePath, id: String, length: Int64, offset: Int64) async throws -> UploadStart {
        let backend = try await requireUsable()
        guard Self.isValidUploadID(id) else { throw EngineError.badRequest("the upload id must be lowercase hex and dashes") }
        guard length >= 0, offset >= 0, offset <= length else { throw EngineError.badRequest("offset and length disagree") }
        guard let parent = path.parent, let name = path.name else { throw EngineError.isDirectory }
        if let done = try backend.ledger.completedUpload(id), done.path == path.string,
           let entry = try backend.ledger.entry(at: path), entry.alive || done.conflictPath != nil {
            return .completed(entry, conflictPath: done.conflictPath)
        }
        guard activeUploads.insert(id).inserted else { throw EngineError.busy }
        do {
            do {
                _ = try await directoryEntry(parent, backend)
            } catch EngineError.notFound {
                throw EngineError.parentMissing
            }
            try checkName(name, in: parent, backend)
            if let existing = try backend.ledger.entry(at: path), existing.alive, existing.kind == .directory {
                throw EngineError.isDirectory
            }
            let partName = RelativePath.partPrefix + id
            let opened: (directory: Int32, part: Int32, size: Int64) = try await offload {
                let directory = try backend.safe.openDirectory(parent)
                do {
                    let free = try backend.safe.freeBytes(in: directory, display: parent.string)
                    guard free >= (length - offset) + Self.spaceReserve else { throw EngineError.noSpace }
                    let part = try backend.safe.openPart(in: directory, name: partName, display: path.string)
                    do {
                        let size = try SafeRoot.size(of: part, display: path.string)
                        guard size == offset else { throw EngineError.offsetMismatch(size) }
                        return (directory, part, size)
                    } catch {
                        close(part)
                        throw error
                    }
                } catch {
                    close(directory)
                    throw error
                }
            }
            return .session(
                UploadSession(id: id, path: path, length: length, size: opened.size, partName: partName, directory: opened.directory, part: opened.part)
            )
        } catch let error as FSError {
            activeUploads.remove(id)
            throw EngineError.from(error)
        } catch {
            activeUploads.remove(id)
            throw error
        }
    }

    public func abandonUpload(_ session: UploadSession, deletePart: Bool = false) {
        activeUploads.remove(session.id)
        if deletePart, let backend { session.discard(using: backend.safe) }
    }

    public func finishUpload(_ session: UploadSession, commit: CommitRequest) async throws -> UploadOutcome {
        defer { activeUploads.remove(session.id) }
        let backend = try await requireUsable()
        guard session.size == session.length else { return .partial(offset: session.size) }
        guard let parent = session.path.parent else { throw EngineError.isDirectory }
        await lock([parent])
        defer { unlock([parent]) }
        do {
            return try await offload { try Self.commitPart(session, commit, backend) }
        } catch let error as FSError {
            session.discard(using: backend.safe)
            throw EngineError.from(error)
        } catch let error as EngineError {
            session.discard(using: backend.safe)
            throw error
        }
    }

    private static func commitPart(_ session: UploadSession, _ commit: CommitRequest, _ backend: Backend) throws -> UploadOutcome {
        let safe = backend.safe, ledger = backend.ledger
        let path = session.path
        guard let name = path.name, let parent = path.parent else { throw EngineError.isDirectory }
        if let mtime = commit.mtimeNs {
            try SafeRoot.setModificationTime(of: session.part, nanoseconds: mtime, display: path.string)
        }
        if fchmod(session.part, mode_t((commit.mode ?? 0o644) & 0o777)) != 0 { throw FSError(.times, errno, path.string) }
        if fsync(session.part) != 0 { throw FSError(.sync, errno, path.string) }

        let current = try safe.facts(in: session.directory, name: name, display: path.string)
        var currentEntry: Entry?
        if let current {
            try ledger.apply([.seen(backend.observe(path, current))])
            currentEntry = try ledger.entry(at: path)
        } else if let known = try ledger.entry(at: path), known.alive {
            try ledger.apply([.gone(path)])
        }
        if let currentEntry, currentEntry.kind == .directory { throw EngineError.isDirectory }

        let conflicted: Bool
        if commit.base < 0 {
            conflicted = false
        } else if commit.base == 0 {
            conflicted = currentEntry != nil
        } else if let currentEntry {
            conflicted = currentEntry.seq != commit.base
        } else {
            conflicted = false
        }

        if conflicted {
            let copyName = try placeConflictCopy(session, name: name, device: commit.device, safe: safe)
            let copyPath = try parent.appending(copyName)
            fsync(session.directory)
            guard let copyFacts = try safe.facts(in: session.directory, name: copyName, display: copyPath.string) else {
                throw EngineError.notFound
            }
            try ledger.apply([.seen(backend.observe(copyPath, copyFacts))])
            guard let copy = try ledger.entry(at: copyPath) else { throw EngineError.notFound }
            try ledger.recordCompletedUpload(session.id, path: path.string, seq: copy.seq, conflictPath: copyPath.string)
            return .conflicted(current: currentEntry, conflictPath: copyPath.string, copy: copy)
        }

        try safe.renameReplacing(
            fromDirectory: session.directory, from: session.partName, toDirectory: session.directory, to: name,
            display: path.string
        )
        fsync(session.directory)
        guard let landed = try safe.facts(in: session.directory, name: name, display: path.string) else { throw EngineError.notFound }
        try ledger.apply([.seen(backend.observe(path, landed))])
        guard let entry = try ledger.entry(at: path) else { throw EngineError.notFound }
        try ledger.recordCompletedUpload(session.id, path: path.string, seq: entry.seq, conflictPath: nil)
        return .committed(entry)
    }

    private static func placeConflictCopy(_ session: UploadSession, name: String, device: String, safe: SafeRoot) throws -> String {
        for attempt in 0..<50 {
            let candidate = conflictName(for: name, device: device, now: Date(), attempt: attempt)
            do {
                try safe.renameWithoutReplacing(
                    fromDirectory: session.directory, from: session.partName, toDirectory: session.directory, to: candidate,
                    display: session.path.string
                )
                return candidate
            } catch let error as FSError where error.isExists {
                continue
            }
        }
        throw EngineError.io(FSError(.rename, EEXIST, session.path.string))
    }

    static func conflictName(for name: String, device: String, now: Date, attempt: Int) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        let cleanDevice = String(device.unicodeScalars.filter { $0.value >= 0x20 && $0 != "/" && $0.value != 0x7F }.prefix(40))
        let split = name.lastIndex(of: ".").flatMap { $0 == name.startIndex ? nil : $0 }
        var stem = split.map { String(name[..<$0]) } ?? name
        let ext = split.map { String(name[$0...]) } ?? ""
        let suffix = " (conflicted copy from \(cleanDevice) \(formatter.string(from: now))\(attempt > 0 ? " \(attempt)" : ""))" + ext
        while stem.utf8.count + suffix.utf8.count > RelativePath.maxComponentBytes, !stem.isEmpty {
            stem.removeLast()
        }
        return stem + suffix
    }

    // MARK: Namespace operations

    public func makeDirectory(_ path: RelativePath, mode: UInt32 = 0o755) async throws -> Entry {
        let backend = try await requireUsable()
        guard let parent = path.parent, let name = path.name else { throw EngineError.exists }
        do {
            _ = try await directoryEntry(parent, backend)
        } catch EngineError.notFound {
            throw EngineError.parentMissing
        }
        try checkName(name, in: parent, backend)
        do {
            try await offload { try backend.safe.makeDirectory(path, mode: mode) }
        } catch let error as FSError where error.isExists {
            guard let existing = try? await fresh(path, backend), existing.kind == .directory else { throw EngineError.exists }
            return existing
        } catch let error as FSError {
            throw EngineError.from(error)
        }
        return try await record(path, backend)
    }

    func record(_ path: RelativePath, _ backend: Backend) async throws -> Entry {
        let facts: FileFacts?
        do {
            facts = try await offload { try backend.safe.facts(path) }
        } catch let error as FSError {
            throw EngineError.from(error)
        }
        guard let facts else { throw EngineError.notFound }
        try backend.ledger.apply([.seen(backend.observe(path, facts))])
        guard let entry = try backend.ledger.entry(at: path), entry.alive else { throw EngineError.notFound }
        return entry
    }

    /// Deletes by moving to `.tailbox/trash/<UTC stamp>/<original path>`, never by unlinking. Where the root
    /// has no trash on the same volume the delete is refused rather than turned into a real one.
    public func moveToTrash(_ path: RelativePath, base: Int64?) async throws -> Entry {
        let backend = try await requireUsable()
        guard !path.isRoot, let parent = path.parent, let name = path.name else { throw EngineError.badRequest("the root cannot be deleted") }
        let entry = try await fresh(path, backend)
        if let base, base >= 0, entry.seq != base { throw EngineError.conflict(current: entry, conflictPath: nil) }
        await lock([parent])
        defer { unlock([parent]) }
        let stamp = Self.stampFormatter().string(from: Date())
        do {
            try await offload {
                let safe = backend.safe
                let trash = try safe.trashDirectory(stamp: stamp)
                defer { close(trash) }
                let holder = try safe.ensureDirectories(below: trash, components: parent.components, display: path.string)
                defer { close(holder) }
                let source = try safe.openDirectory(parent)
                defer { close(source) }
                var destination = name
                for attempt in 1...100 {
                    do {
                        try safe.renameWithoutReplacing(
                            fromDirectory: source, from: name, toDirectory: holder, to: destination, display: path.string
                        )
                        break
                    } catch let error as FSError where error.isExists {
                        destination = Self.trashName(name, attempt: attempt)
                        if attempt == 100 { throw error }
                    }
                }
                fsync(source)
            }
        } catch let error as FSError {
            if error.isCrossDevice { throw EngineError.trashUnavailable }
            throw EngineError.from(error)
        }
        try backend.ledger.apply([.gone(path)])
        guard let tombstone = try backend.ledger.entry(at: path) else { throw EngineError.notFound }
        return tombstone
    }

    static func trashName(_ name: String, attempt: Int) -> String {
        let suffix = "-\(attempt)"
        var stem = name
        while stem.utf8.count + suffix.utf8.count > RelativePath.maxComponentBytes, !stem.isEmpty { stem.removeLast() }
        return stem + suffix
    }

    public func move(from: RelativePath, to: RelativePath, base: Int64?) async throws -> Entry {
        let backend = try await requireUsable()
        guard !from.isRoot, !to.isRoot, let fromParent = from.parent, let toParent = to.parent, let toName = to.name,
              let fromName = from.name else { throw EngineError.badRequest("the root cannot be moved") }
        guard !to.isDescendant(of: from) else { throw EngineError.badRequest("a directory cannot move into itself") }
        let source = try await fresh(from, backend)
        if let base, base >= 0, source.seq != base { throw EngineError.conflict(current: source, conflictPath: nil) }
        do {
            _ = try await directoryEntry(toParent, backend)
        } catch EngineError.notFound {
            throw EngineError.parentMissing
        }
        try checkName(toName, in: toParent, backend)
        await lock([fromParent, toParent])
        do {
            try await offload {
                let safe = backend.safe
                let sourceDirectory = try safe.openDirectory(fromParent)
                defer { close(sourceDirectory) }
                let targetDirectory = try safe.openDirectory(toParent)
                defer { close(targetDirectory) }
                if let occupant = try safe.facts(in: targetDirectory, name: toName, display: to.string) {
                    let sourceFacts = try safe.facts(in: sourceDirectory, name: fromName, display: from.string)
                    guard let sourceFacts, sourceFacts.inode == occupant.inode, sourceFacts.device == occupant.device else {
                        throw EngineError.exists
                    }
                    try safe.renameReplacing(
                        fromDirectory: sourceDirectory, from: fromName, toDirectory: targetDirectory, to: toName, display: to.string
                    )
                } else {
                    try safe.renameWithoutReplacing(
                        fromDirectory: sourceDirectory, from: fromName, toDirectory: targetDirectory, to: toName, display: to.string
                    )
                }
                fsync(sourceDirectory)
                fsync(targetDirectory)
            }
        } catch let error as FSError {
            unlock([fromParent, toParent])
            throw EngineError.from(error)
        } catch {
            unlock([fromParent, toParent])
            throw error
        }
        unlock([fromParent, toParent])
        try await refresh(directory: fromParent)
        if !(fromParent == toParent) { try await refresh(directory: toParent) }
        guard let moved = try backend.ledger.entry(at: to), moved.alive else { throw EngineError.notFound }
        return moved
    }

    /// How many bytes of an interrupted upload are on disk, which is where the client picks up.
    public func uploadOffset(path: RelativePath, id: String) async throws -> Int64 {
        let backend = try await requireUsable()
        guard Self.isValidUploadID(id) else { throw EngineError.badRequest("the upload id must be lowercase hex and dashes") }
        guard let parent = path.parent else { throw EngineError.isDirectory }
        do {
            return try await offload {
                let directory = try backend.safe.openDirectory(parent)
                defer { close(directory) }
                return try backend.safe.facts(in: directory, name: RelativePath.partPrefix + id, display: path.string)?.size ?? 0
            }
        } catch let error as FSError {
            if error.isNotFound { return 0 }
            throw EngineError.from(error)
        }
    }
}
