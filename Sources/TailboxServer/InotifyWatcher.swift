#if canImport(Glibc)
import Foundation
import Glibc
import Logging
import TailboxCore

/// Linux change notification. inotify watches one directory at a time, so every directory the ledger knows is
/// watched and the engine tells us of each new one. If the kernel's watch limit is hit, the watcher says so and
/// the engine falls back to scanning more often: events are an accelerator, the scan is the guarantee.
final class InotifyWatcher: RootWatcher, @unchecked Sendable {
    private static let mask = UInt32(
        IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_CLOSE_WRITE | IN_ATTRIB | IN_MODIFY
            | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR | IN_DONT_FOLLOW | IN_EXCL_UNLINK
    )

    private let engine: RootEngine
    private let rootPath: String
    private let logger: Logger
    private let collector = DirtyCollector()
    private let lock = NSLock()
    private var queuedAdds: [RelativePath] = []
    private var running = false
    private var descriptor: Int32 = -1
    private var thread: Thread?
    private var watchPaths: [Int32: RelativePath] = [:]
    private var exhausted = false

    init(engine: RootEngine, rootPath: String, logger: Logger) {
        self.engine = engine
        self.rootPath = rootPath
        self.logger = logger
    }

    func start() async {
        descriptor = inotify_init1(Int32(IN_NONBLOCK | IN_CLOEXEC))
        guard descriptor >= 0 else {
            logger.warning("inotify unavailable (\(String(cString: strerror(errno)))); scanning more often instead")
            await engine.setDegraded(true)
            return
        }
        running = true
        let watcher = self
        await engine.setDirectoryObserver { [watcher] directory in watcher.add(directory) }
        add(.root)
        for directory in await engine.allDirectories() { add(directory) }
        let thread = Thread { [watcher] in watcher.loop() }
        thread.name = "tailbox.inotify"
        thread.qualityOfService = .utility
        self.thread = thread
        thread.start()
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    func add(_ directory: RelativePath) {
        lock.lock()
        queuedAdds.append(directory)
        lock.unlock()
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func takeAdds() -> [RelativePath] {
        lock.lock()
        defer { lock.unlock() }
        let adds = queuedAdds
        queuedAdds.removeAll(keepingCapacity: true)
        return adds
    }

    private func loop() {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var descriptorSet = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        while isRunning() {
            for directory in takeAdds() { watch(directory) }
            _ = poll(&descriptorSet, 1, 500)
            while true {
                let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                if count <= 0 { break }
                parse(buffer, count: count)
            }
            flush()
        }
        close(descriptor)
    }

    private func watch(_ directory: RelativePath) {
        let absolute = directory.isRoot ? rootPath : rootPath + "/" + directory.string
        let id = inotify_add_watch(descriptor, absolute, Self.mask)
        if id >= 0 {
            watchPaths[id] = directory
            return
        }
        switch errno {
        case ENOSPC where !exhausted:
            exhausted = true
            logger.warning("inotify watch limit reached; scanning more often instead of relying on events")
            Task { [engine] in await engine.setDegraded(true) }
        case ENOENT, ENOTDIR, ELOOP, EACCES:
            break
        default:
            break
        }
    }

    private func parse(_ buffer: [UInt8], count: Int) {
        buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<inotify_event>.size <= count {
                let event = raw.loadUnaligned(fromByteOffset: offset, as: inotify_event.self)
                offset += MemoryLayout<inotify_event>.size + Int(event.len)
                if event.mask & UInt32(IN_Q_OVERFLOW) != 0 {
                    collector.markOverflow()
                    continue
                }
                guard let directory = watchPaths[event.wd] else { continue }
                if event.mask & UInt32(IN_IGNORED) != 0 {
                    watchPaths[event.wd] = nil
                    continue
                }
                if event.mask & UInt32(IN_DELETE_SELF | IN_MOVE_SELF) != 0 {
                    collector.mark(directory.parent ?? .root)
                    continue
                }
                collector.mark(directory)
            }
        }
    }

    private func flush() {
        let released = collector.release()
        if released.overflow {
            Task { [engine] in await engine.noteOverflow() }
        }
        guard !released.directories.isEmpty || !released.subtrees.isEmpty else { return }
        Task { [engine] in
            for directory in released.subtrees { await engine.markDirty(directory, recursive: true) }
            for directory in released.directories { await engine.markDirty(directory) }
        }
    }
}
#endif
