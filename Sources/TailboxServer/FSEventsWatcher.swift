#if canImport(Darwin)
import CoreServices
import Foundation
import Logging
import TailboxCore

/// macOS change notification. One FSEvents stream covers the whole tree, so there is nothing to add per
/// directory; a dropped or coalesced event just asks for a rescan of the subtree it names. The stream also reports
/// everything the ignore rules hide (`~/Library`, build folders), which is dropped here, before it can flood the
/// collector with directories no scan would read.
final class FSEventsWatcher: RootWatcher, @unchecked Sendable {
    private let engine: RootEngine
    private let rootPath: String
    private let rules: IgnoreRules
    private let logger: Logger
    private let collector = DirtyCollector()
    private let queue = DispatchQueue(label: "tailbox.fsevents", qos: .utility)
    private var stream: FSEventStreamRef?
    private var timer: DispatchSourceTimer?

    init(engine: RootEngine, rootPath: String, rules: IgnoreRules, logger: Logger) {
        self.engine = engine
        self.rootPath = rootPath
        self.rules = rules
        self.logger = logger
    }

    func start() async {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil
        )
        let flags = UInt32(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot
                | kFSEventStreamCreateFlagUseCFTypes
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FSEventsWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: CFArray.self) as? [String] ?? []
            watcher.handle(list, Array(UnsafeBufferPointer(start: eventFlags, count: count)))
        }
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [rootPath] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags
        ) else {
            logger.warning("FSEvents unavailable; scanning more often instead")
            await engine.setDegraded(true)
            return
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        if FSEventStreamStart(stream) {
            logger.info("watching \(rootPath) with FSEvents")
            await engine.setDegraded(false)
        } else {
            logger.warning("FSEvents refused to start for \(rootPath); scanning more often instead")
            await engine.setDegraded(true)
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.flush() }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
    }

    private func handle(_ paths: [String], _ flags: [FSEventStreamEventFlags]) {
        let prefix = rootPath + "/"
        logger.debug("fsevents: \(paths.count) events, first \(paths.first ?? "-")")
        for (path, flag) in zip(paths, flags) {
            let relative = path == rootPath ? "" : (path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil)
            guard let relative, let item = try? RelativePath(validating: relative), !rules.covers(item) else { continue }
            let dropped = FSEventStreamEventFlags(
                kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                    | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
            )
            if flag & dropped != 0 {
                collector.markSubtree(item)
                continue
            }
            collector.mark(item.parent ?? .root)
            if flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0 { collector.mark(item) }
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
