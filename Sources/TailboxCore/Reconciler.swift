import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

struct StepResult: Sendable {
    var subdirectories: [RelativePath] = []
    var changed: [Entry] = []
    var skippedNames = 0
    var unreadable = 0
    var vanished = false
}

/// Brings the ledger's idea of one directory in line with the file system, one level at a time.
///
/// A name that cannot be examined (denied, or gone since `readdir`) is left exactly as the ledger has it:
/// not being able to see something is never evidence that it was deleted.
struct Reconciler: Sendable {
    static let stalePartAge: TimeInterval = 24 * 3600

    let safe: SafeRoot
    let ledger: Ledger
    let rules: IgnoreRules

    func step(_ directory: RelativePath, now: Date = Date()) throws -> StepResult {
        let listed: (listing: DirectoryListing, unreadableNames: Set<String>)
        do {
            listed = try safe.list(directory)
        } catch let error as FSError where error.isNotFound || error.isLoop {
            if directory.isRoot { throw EngineError.unavailable("the root directory is gone") }
            var result = StepResult(vanished: true)
            result.changed = try ledger.apply([.gone(directory)], now: now)
            return result
        }
        var result = StepResult(skippedNames: listed.listing.skippedNames, unreadable: listed.listing.unreadable)
        let existing = try ledger.children(of: directory)
        var existingByName: [Data: Entry] = [:]
        for entry in existing { existingByName[Data(Self.lastComponent(entry.path).utf8)] = entry }
        let names = Set(listed.listing.items.map(\.name))
        var changes: [LedgerChange] = []
        var seen = Set<Data>()
        for item in listed.listing.items {
            if item.name.hasPrefix(RelativePath.partPrefix) {
                removeIfStale(item, in: directory, now: now)
                continue
            }
            if rules.ignores(name: item.name, in: directory, siblings: names) { continue }
            guard let path = try? directory.appending(item.name) else {
                result.skippedNames += 1
                continue
            }
            let key = Data(item.name.utf8)
            seen.insert(key)
            let mountpoint = item.facts.kind == .directory && item.facts.device != safe.device
            let observed = Observed(
                path: path, kind: item.facts.kind, size: item.facts.size, mtimeNs: item.facts.mtimeNs,
                mode: item.facts.mode, inode: item.facts.inode, symlinkTarget: item.facts.symlinkTarget,
                mountpoint: mountpoint
            )
            let old = existingByName[key]
            if old == nil || observed.differs(from: old!) {
                changes.append(.seen(observed))
                if mountpoint, old?.mountpoint != true {
                    for child in try ledger.children(of: path) {
                        if let childPath = try? RelativePath(validating: child.path) { changes.append(.gone(childPath)) }
                    }
                }
            }
            if item.facts.kind == .directory, !mountpoint { result.subdirectories.append(path) }
        }
        for entry in existing {
            let name = Self.lastComponent(entry.path)
            guard !seen.contains(Data(name.utf8)), !listed.unreadableNames.contains(name) else { continue }
            if let path = try? RelativePath(validating: entry.path) { changes.append(.gone(path)) }
        }
        result.changed = try ledger.apply(changes, now: now)
        return result
    }

    private func removeIfStale(_ item: DirectoryItem, in directory: RelativePath, now: Date) {
        let modified = Double(item.facts.mtimeNs) / 1_000_000_000
        guard item.facts.kind == .file, now.timeIntervalSince1970 - modified > Self.stalePartAge else { return }
        guard let descriptor = try? safe.openDirectory(directory) else { return }
        defer { close(descriptor) }
        safe.removeName(in: descriptor, name: item.name, display: directory.string)
    }

    static func lastComponent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }
}
