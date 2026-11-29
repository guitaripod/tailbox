import Foundation
import Logging
import TailboxCore

/// Collects the directories a watcher says changed and releases each at most once per `minimumInterval`, so a
/// log file written every second costs one rescan every two, not one per write. A burst of more distinct
/// directories than `overflowThreshold` (a checkout, an unpacked archive) is folded into the subtrees of their
/// ancestors `coarseDepth` levels down, so it rescans those subtrees rather than the whole root.
final class DirtyCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Set<RelativePath>()
    private var pendingSubtrees = Set<RelativePath>()
    private var lastRelease: [RelativePath: Date] = [:]
    private var overflowed = false
    private let minimumInterval: TimeInterval
    private let overflowThreshold: Int
    private let coarseDepth: Int

    init(minimumInterval: TimeInterval = 2, overflowThreshold: Int = 20_000, coarseDepth: Int = 2) {
        self.minimumInterval = minimumInterval
        self.overflowThreshold = overflowThreshold
        self.coarseDepth = coarseDepth
    }

    func mark(_ directory: RelativePath) {
        lock.lock()
        pending.insert(directory)
        if pending.count > overflowThreshold {
            pendingSubtrees.formUnion(pending.map(coarse))
            pending.removeAll()
        }
        lock.unlock()
    }

    /// The ancestor of `directory` at most `coarseDepth` levels below the root, whose subtree covers it.
    private func coarse(_ directory: RelativePath) -> RelativePath {
        let parts = directory.string.split(separator: "/", omittingEmptySubsequences: true).prefix(coarseDepth)
        return (try? RelativePath(validating: parts.joined(separator: "/"))) ?? .root
    }

    /// What waits for the next release, for tests.
    var pendingCount: (directories: Int, subtrees: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (pending.count, pendingSubtrees.count)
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

func makeWatcher(engine: RootEngine, rootPath: String, rules: IgnoreRules, logger: Logger) -> RootWatcher {
    #if canImport(Darwin)
    FSEventsWatcher(engine: engine, rootPath: rootPath, rules: rules, logger: logger)
    #else
    InotifyWatcher(engine: engine, rootPath: rootPath, logger: logger)
    #endif
}
