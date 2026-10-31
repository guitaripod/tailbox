import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

public struct FSError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Operation: String, Sendable {
        case open, stat, list, read, write, rename, link, unlink, mkdir, rmdir, readlink, sync, truncate, times, statfs
    }

    public var operation: Operation
    public var code: Int32
    public var path: String

    public init(_ operation: Operation, _ code: Int32, _ path: String) {
        self.operation = operation
        self.code = code
        self.path = path
    }

    public var isNotFound: Bool { code == ENOENT || code == ENOTDIR }
    public var isExists: Bool { code == EEXIST || code == ENOTEMPTY }
    public var isDenied: Bool { code == EACCES || code == EPERM }
    public var isNoSpace: Bool { code == ENOSPC || code == EDQUOT }
    public var isLoop: Bool { code == ELOOP }
    public var isCrossDevice: Bool { code == EXDEV }

    public var description: String {
        "\(operation.rawValue) \(path): \(String(cString: strerror(code)))"
    }
}

/// What `fstatat` said about one name.
public struct FileFacts: Sendable, Equatable {
    public var kind: EntryKind
    public var size: Int64
    public var mtimeNs: Int64
    public var mode: UInt32
    public var inode: UInt64
    public var device: UInt64
    public var symlinkTarget: String?
}

public struct DirectoryItem: Sendable {
    public var name: String
    public var facts: FileFacts
}

public struct DirectoryListing: Sendable {
    public var items: [DirectoryItem]
    public var skippedNames: Int
    public var unreadable: Int
}

/// Every file operation a root performs, done relative to an open directory descriptor with
/// `O_NOFOLLOW`. A symlink inside the root can therefore never carry a request outside it, and a
/// directory swapped for a link between two calls fails with `ELOOP` instead of being followed.
public final class SafeRoot: @unchecked Sendable {
    public let path: String
    public let device: UInt64
    let rootFD: Int32

    public init(path: String) throws {
        guard let resolved = realpath(path, nil) else { throw FSError(.open, errno, path) }
        defer { free(resolved) }
        self.path = String(cString: resolved)
        let descriptor = open(self.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw FSError(.open, errno, path) }
        var st = stat()
        guard fstat(descriptor, &st) == 0 else {
            let code = errno
            close(descriptor)
            throw FSError(.stat, code, path)
        }
        self.rootFD = descriptor
        self.device = UInt64(truncatingIfNeeded: st.st_dev)
    }

    deinit {
        close(rootFD)
    }

    public func rootFacts() throws -> FileFacts {
        var st = stat()
        guard fstat(rootFD, &st) == 0 else { throw FSError(.stat, errno, path) }
        return Self.facts(from: st, symlinkTarget: nil)
    }

    /// Opens a directory, walking one component at a time. The caller closes the descriptor.
    public func openDirectory(_ relative: RelativePath) throws -> Int32 {
        var current = openat(rootFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard current >= 0 else { throw FSError(.open, errno, relative.string) }
        for component in relative.components {
            let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let code = errno
            close(current)
            guard next >= 0 else { throw FSError(.open, code, relative.string) }
            current = next
        }
        return current
    }

    public func facts(_ relative: RelativePath) throws -> FileFacts? {
        guard let parent = relative.parent, let name = relative.name else { return try rootFacts() }
        let directory: Int32
        do {
            directory = try openDirectory(parent)
        } catch let error as FSError where error.isNotFound {
            return nil
        }
        defer { close(directory) }
        return try facts(in: directory, name: name, display: relative.string)
    }

    public func facts(in directory: Int32, name: String, display: String) throws -> FileFacts? {
        var st = stat()
        guard fstatat(directory, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return nil }
            throw FSError(.stat, code, display)
        }
        var target: String?
        if (st.st_mode & S_IFMT) == S_IFLNK {
            target = try readLink(in: directory, name: name, display: display)
        }
        return Self.facts(from: st, symlinkTarget: target)
    }

    private func readLink(in directory: Int32, name: String, display: String) throws -> String {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
            readlinkat(directory, name, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count - 1)
        }
        guard count >= 0 else { throw FSError(.readlink, errno, display) }
        return String(decoding: buffer[0..<count], as: UTF8.self)
    }

    /// Lists a directory. Names that are not valid UTF-8 cannot travel as JSON and are counted, not
    /// listed. An entry that cannot be examined (permission denied, or gone since `readdir`) is left
    /// out of the listing and counted, never mistaken for a deletion by the caller.
    public func list(_ relative: RelativePath) throws -> (listing: DirectoryListing, unreadableNames: Set<String>) {
        let directory = try openDirectory(relative)
        return try Self.list(directoryFD: directory, display: relative.string)
    }

    static func list(directoryFD: Int32, display: String) throws -> (listing: DirectoryListing, unreadableNames: Set<String>) {
        let handle = dup(directoryFD)
        guard handle >= 0 else {
            let code = errno
            close(directoryFD)
            throw FSError(.list, code, display)
        }
        close(directoryFD)
        guard let stream = fdopendir(handle) else {
            let code = errno
            close(handle)
            throw FSError(.list, code, display)
        }
        defer { closedir(stream) }
        rewinddir(stream)
        let directoryDescriptor = dirfd(stream)
        var items: [DirectoryItem] = []
        var skipped = 0
        var unreadableNames = Set<String>()
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw FSError(.list, errno, display) }
                break
            }
            let rawName = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: UInt8.self, capacity: Int(NAME_MAX) + 1) { pointer in
                    Array(UnsafeBufferPointer(start: pointer, count: strlen(UnsafeRawPointer(pointer).assumingMemoryBound(to: CChar.self))))
                }
            }
            if rawName == [0x2E] || rawName == [0x2E, 0x2E] { continue }
            guard let name = String(validating: rawName, as: UTF8.self) else {
                skipped += 1
                continue
            }
            var st = stat()
            guard fstatat(directoryDescriptor, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                unreadableNames.insert(name)
                continue
            }
            let mode = st.st_mode & S_IFMT
            guard mode == S_IFREG || mode == S_IFDIR || mode == S_IFLNK else { continue }
            var target: String?
            if mode == S_IFLNK {
                var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
                let count = buffer.withUnsafeMutableBytes { raw -> Int in
                    readlinkat(directoryDescriptor, name, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count - 1)
                }
                guard count >= 0 else {
                    unreadableNames.insert(name)
                    continue
                }
                target = String(decoding: buffer[0..<count], as: UTF8.self)
            }
            items.append(DirectoryItem(name: name, facts: facts(from: st, symlinkTarget: target)))
        }
        return (DirectoryListing(items: items, skippedNames: skipped, unreadable: unreadableNames.count), unreadableNames)
    }

    /// Opens a regular file for reading. Anything else (a directory, a link, a FIFO) is refused so a
    /// read can never block on a pipe or wander through a link.
    public func openFile(_ relative: RelativePath) throws -> (fd: Int32, facts: FileFacts) {
        guard let parent = relative.parent, let name = relative.name else { throw FSError(.open, EISDIR, relative.string) }
        let directory = try openDirectory(parent)
        defer { close(directory) }
        let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw FSError(.open, errno, relative.string) }
        var st = stat()
        guard fstat(descriptor, &st) == 0 else {
            let code = errno
            close(descriptor)
            throw FSError(.stat, code, relative.string)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            throw FSError(.open, (st.st_mode & S_IFMT) == S_IFDIR ? EISDIR : EINVAL, relative.string)
        }
        return (descriptor, Self.facts(from: st, symlinkTarget: nil))
    }

    /// Opens, creating it if need be, the private file an upload accumulates in beside its eventual name.
    public func openPart(in directory: Int32, name: String, display: String) throws -> Int32 {
        let descriptor = openat(directory, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw FSError(.open, errno, display) }
        return descriptor
    }

    public func renameReplacing(
        fromDirectory: Int32, from: String, toDirectory: Int32, to: String, display: String
    ) throws {
        guard renameat(fromDirectory, from, toDirectory, to) == 0 else { throw FSError(.rename, errno, display) }
    }

    /// Moves a name without ever replacing one. A hard link fails with `EEXIST` if the target is taken;
    /// where links are not supported the fallback checks first, which leaves a window of microseconds
    /// that only a concurrent writer on the same volume can hit.
    public func renameWithoutReplacing(
        fromDirectory: Int32, from: String, toDirectory: Int32, to: String, display: String
    ) throws {
        if linkat(fromDirectory, from, toDirectory, to, 0) == 0 {
            guard unlinkat(fromDirectory, from, 0) == 0 else { throw FSError(.unlink, errno, display) }
            return
        }
        let code = errno
        guard code == EPERM || code == ENOTSUP || code == EOPNOTSUPP || code == EXDEV || code == EMLINK else {
            throw FSError(.link, code, display)
        }
        var st = stat()
        if fstatat(toDirectory, to, &st, AT_SYMLINK_NOFOLLOW) == 0 { throw FSError(.link, EEXIST, display) }
        guard renameat(fromDirectory, from, toDirectory, to) == 0 else { throw FSError(.rename, errno, display) }
    }

    public func makeDirectory(_ relative: RelativePath, mode: UInt32) throws {
        guard let parent = relative.parent, let name = relative.name else { throw FSError(.mkdir, EEXIST, relative.string) }
        let directory = try openDirectory(parent)
        defer { close(directory) }
        guard mkdirat(directory, name, mode_t(mode & 0o777)) == 0 else { throw FSError(.mkdir, errno, relative.string) }
    }

    public func remove(_ relative: RelativePath, directory isDirectory: Bool) throws {
        guard let parent = relative.parent, let name = relative.name else { throw FSError(.unlink, EBUSY, relative.string) }
        let directory = try openDirectory(parent)
        defer { close(directory) }
        guard unlinkat(directory, name, isDirectory ? AT_REMOVEDIR : 0) == 0 else {
            throw FSError(isDirectory ? .rmdir : .unlink, errno, relative.string)
        }
    }

    public func removeName(in directory: Int32, name: String, display: String) {
        _ = unlinkat(directory, name, 0)
    }

    public func freeBytes(in directory: Int32, display: String) throws -> Int64 {
        var info = statvfs()
        guard fstatvfs(directory, &info) == 0 else { throw FSError(.statfs, errno, display) }
        return Int64(info.f_bavail) * Int64(info.f_frsize)
    }

    /// Creates every missing directory of `components` below `base` (a directory descriptor) and
    /// returns an open descriptor on the last one.
    public func ensureDirectories(below base: Int32, components: [String], display: String) throws -> Int32 {
        var current = dup(base)
        guard current >= 0 else { throw FSError(.open, errno, display) }
        for component in components {
            if mkdirat(current, component, 0o700) != 0, errno != EEXIST {
                let code = errno
                close(current)
                throw FSError(.mkdir, code, display)
            }
            let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let code = errno
            close(current)
            guard next >= 0 else { throw FSError(.open, code, display) }
            current = next
        }
        return current
    }

    static func facts(from st: stat, symlinkTarget: String?) -> FileFacts {
        let format = st.st_mode & S_IFMT
        let kind: EntryKind = format == S_IFDIR ? .directory : (format == S_IFLNK ? .symlink : .file)
        return FileFacts(
            kind: kind,
            size: kind == .file ? Int64(st.st_size) : 0,
            mtimeNs: modificationNanoseconds(st),
            mode: UInt32(st.st_mode & 0o7777),
            inode: UInt64(st.st_ino),
            device: UInt64(truncatingIfNeeded: st.st_dev),
            symlinkTarget: symlinkTarget
        )
    }

    static func modificationNanoseconds(_ st: stat) -> Int64 {
        #if canImport(Darwin)
        Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        #else
        Int64(st.st_mtim.tv_sec) * 1_000_000_000 + Int64(st.st_mtim.tv_nsec)
        #endif
    }
}

extension SafeRoot {
    /// Reads a small file in one go; anything over `limit` bytes is refused.
    public func readSmallFile(_ relative: RelativePath, limit: Int = 64 * 1024) throws -> Data {
        let (descriptor, facts) = try openFile(relative)
        defer { close(descriptor) }
        guard facts.size <= Int64(limit) else { throw FSError(.read, EFBIG, relative.string) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0 { throw FSError(.read, errno, relative.string) }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }

    /// Writes a new file whole and durably: a part file, `fsync`, then a rename into place.
    public func writeFile(_ data: Data, in directory: Int32, name: String, display: String) throws {
        let part = RelativePath.partPrefix + UUID().uuidString.lowercased()
        let descriptor = try openPart(in: directory, name: part, display: display)
        var failure: FSError?
        data.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let count = write(descriptor, raw.baseAddress! + written, raw.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    failure = FSError(.write, errno, display)
                    return
                }
                written += count
            }
            if fsync(descriptor) != 0 { failure = FSError(.sync, errno, display) }
        }
        close(descriptor)
        if let failure {
            removeName(in: directory, name: part, display: display)
            throw failure
        }
        try renameReplacing(fromDirectory: directory, from: part, toDirectory: directory, to: name, display: display)
    }

    public func syncDirectory(_ descriptor: Int32, display: String) {
        _ = fsync(descriptor)
    }

    /// Deletes `name` below `directory` and everything under it, without following a single link. Names
    /// that `list` could not decode are invisible to it, so a directory holding one fails its final `rmdir`
    /// with `ENOTEMPTY` rather than losing data silently.
    public func removeTree(in directory: Int32, name: String, display: String) throws {
        if unlinkat(directory, name, 0) == 0 { return }
        guard errno == EISDIR || errno == EPERM || errno == EACCES else { throw FSError(.unlink, errno, display) }
        let child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw FSError(.open, errno, display) }
        let (listing, _) = try Self.list(directoryFD: child, display: display)
        let again = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard again >= 0 else { throw FSError(.open, errno, display) }
        defer { close(again) }
        for item in listing.items {
            try removeTree(in: again, name: item.name, display: display + "/" + item.name)
        }
        guard unlinkat(directory, name, AT_REMOVEDIR) == 0 else { throw FSError(.rmdir, errno, display) }
    }

    public func trashDirectory(stamp: String) throws -> Int32 {
        let rootCopy = dup(rootFD)
        guard rootCopy >= 0 else { throw FSError(.open, errno, ".tailbox") }
        defer { close(rootCopy) }
        return try ensureDirectories(
            below: rootCopy, components: [RelativePath.metaDirectory, "trash", stamp], display: ".tailbox/trash"
        )
    }

    public func metaDirectory() throws -> Int32 {
        let rootCopy = dup(rootFD)
        guard rootCopy >= 0 else { throw FSError(.open, errno, ".tailbox") }
        defer { close(rootCopy) }
        return try ensureDirectories(below: rootCopy, components: [RelativePath.metaDirectory], display: ".tailbox")
    }
}

extension SafeRoot {
    public static func size(of descriptor: Int32, display: String) throws -> Int64 {
        var st = stat()
        guard fstat(descriptor, &st) == 0 else { throw FSError(.stat, errno, display) }
        return Int64(st.st_size)
    }

    /// Stamps a file's modification time to the nanosecond and leaves its access time at "now".
    public static func setModificationTime(of descriptor: Int32, nanoseconds: Int64, display: String) throws {
        #if canImport(Darwin)
        let now = Int(-1)
        #else
        let now = Int((1 << 30) - 1)
        #endif
        var times = [
            timespec(tv_sec: 0, tv_nsec: now),
            timespec(tv_sec: Int(nanoseconds / 1_000_000_000), tv_nsec: Int(nanoseconds % 1_000_000_000)),
        ]
        guard futimens(descriptor, &times) == 0 else { throw FSError(.times, errno, display) }
    }
}
