import Foundation
import Logging
import TailboxCore

/// Collects the directories a watcher says changed and releases each at most once per `minimumInterval`, so a
/// log file written every second costs one rescan every two, not one per write.
final class DirtyCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Set<RelativePath>()
    private var pendingSubtrees = Set<RelativePath>()
    private var lastRelease: [RelativePath: Date] = [:]
    private var overflowed = false
    private let minimumInterval: TimeInterval
    private let overflowThreshold: Int

    init(minimumInterval: TimeInterval = 2, overflowThreshold: Int = 20_000) {
        self.minimumInterval = minimumInterval
        self.overflowThreshold = overflowThreshold
    }

    func mark(_ directory: RelativePath) {
        lock.lock()
        pending.insert(directory)
        if pending.count > overflowThreshold {
            pending.removeAll()
            overflowed = true
        }
        lock.unlock()
    }

    /// A directory whose whole subtree an overflowed stream says must be read again.
    func markSubtree(_ directory: RelativePath) {
        lock.lock()
        pendingSubtrees.insert(directory)
        lock.unlock()
    }

    func markOverflow() {
        lock.lock()
        overflowed = true
        lock.unlock()
    }

    func release(now: Date = Date()) -> (directories: [RelativePath], subtrees: [RelativePath], overflow: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let overflow = overflowed
        overflowed = false
        var ready: [RelativePath] = []
        for directory in pending {
            if let last = lastRelease[directory], now.timeIntervalSince(last) < minimumInterval { continue }
            ready.append(directory)
        }
        for directory in ready {
            pending.remove(directory)
            lastRelease[directory] = now
        }
        if lastRelease.count > 50_000 {
            lastRelease = lastRelease.filter { now.timeIntervalSince($0.value) < minimumInterval }
        }
        let subtrees = Array(pendingSubtrees.filter {
            guard let last = lastRelease[$0] else { return true }
            return now.timeIntervalSince(last) >= minimumInterval
        })
        for directory in subtrees { lastRelease[directory] = now }
        pendingSubtrees.subtract(subtrees)
        return (ready, subtrees, overflow)
    }
}

protocol RootWatcher: AnyObject, Sendable {
    func start() async
    func stop()
}

func makeWatcher(engine: RootEngine, rootPath: String, logger: Logger) -> RootWatcher {
    #if canImport(Darwin)
    FSEventsWatcher(engine: engine, rootPath: rootPath, logger: logger)
    #else
    InotifyWatcher(engine: engine, rootPath: rootPath, logger: logger)
    #endif
}
