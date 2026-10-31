import Crypto
import Foundation
import Testing

@testable import TailboxClient
@testable import TailboxCore
@testable import TailboxServer

struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

private func hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

struct Snapshot: Equatable, CustomStringConvertible {
    var kind: EntryKind
    var size: Int64

    var description: String { "\(kind.rawValue):\(size)" }
}

/// Randomised operations from several workers, some through the client and some straight on the disk the way
/// a person at the keyboard would, then a comparison of three views of the same tree: the disk, the change feed
/// replayed from zero, and the change feed followed incrementally for the whole run.
@Suite(.serialized) struct SoakTests {
    @Test func randomisedOperationsKeepLedgerAndDiskInAgreement() async throws {
        let environment = ProcessInfo.processInfo.environment
        let seconds = Double(environment["TAILBOX_SOAK_SECONDS"] ?? "") ?? 4
        let seed = UInt64(environment["TAILBOX_SOAK_SEED"] ?? "") ?? UInt64.random(in: 1...UInt64.max)
        print("soak: \(seconds)s, seed \(seed)")

        let harness = try Harness()
        try await harness.start()
        let client = try await harness.enrolled(as: "soaker")
        let problems = LockedBox<[String]>([])
        let expected = LockedBox<[String: String]>([:])
        let deadline = Date().addingTimeInterval(seconds)
        let follower = Follower(client: client)
        let followTask = Task { await follower.run() }

        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<4 {
                group.addTask {
                    await Self.work(
                        worker: worker, seed: seed &+ UInt64(worker), deadline: deadline, harness: harness, client: client,
                        expected: expected, problems: problems
                    )
                }
            }
        }

        followTask.cancel()
        _ = await followTask.value
        try await Self.settle(client: client, harness: harness)
        let diskView = try Self.snapshotDisk(harness.root)
        let zeroView = try await Self.replay(client: client, from: 0)
        try await follower.catchUp()
        let followedView = await follower.model

        var report: [String] = problems.withLock { $0 }
        report += Self.diff("feed from 0", zeroView, against: diskView)
        report += Self.diff("followed feed", followedView, against: diskView)
        for (path, digest) in expected.withLock({ $0 }) {
            guard let data = try? Data(contentsOf: harness.root.appendingPathComponent(path)) else {
                report.append("expected file missing on disk: \(path)")
                continue
            }
            if hex(data) != digest { report.append("content differs on disk: \(path)") }
        }
        let leftovers = (diskView.keys).filter { $0.contains(RelativePath.partPrefix) }
        report += leftovers.map { "leftover part file: \($0)" }
        print("soak: \(diskView.count) paths, \(expected.withLock { $0.count }) tracked files, \(report.count) problems")
        #expect(report.isEmpty, "seed \(seed): \(report.prefix(20).joined(separator: "\n"))")
        await harness.stop()
    }

    static func work(
        worker: Int, seed: UInt64, deadline: Date, harness: Harness, client: TailboxClient,
        expected: LockedBox<[String: String]>, problems: LockedBox<[String]>
    ) async {
        var random = SplitMix(state: seed)
        let base = "w\(worker)"
        var known: [String: String] = [:]
        var counter = 0
        let scratch = harness.base.appendingPathComponent("scratch-\(worker)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        func problem(_ text: String) { problems.withLock { $0.append("worker \(worker): \(text)") } }
        func randomDirectory() -> String {
            let depth = Int.random(in: 0...2, using: &random)
            return ([base] + (0..<depth).map { _ in "d\(Int.random(in: 0..<3, using: &random))" }).joined(separator: "/")
        }
        func payload() -> Data {
            let roll = Int.random(in: 0..<100, using: &random)
            let size = roll < 10 ? 0 : (roll < 60 ? Int.random(in: 1...2000, using: &random) : (roll < 97 ? Int.random(in: 2000...200_000, using: &random) : 3_000_000))
            var data = Data(count: size)
            let salt = random.next()
            data.withUnsafeMutableBytes { raw in
                for index in 0..<raw.count { raw[index] = UInt8(truncatingIfNeeded: salt &+ UInt64(index) &* 131) }
            }
            return data
        }
        func ensureDirectories(_ path: String) async throws {
            var current = ""
            for part in path.split(separator: "/") {
                current = current.isEmpty ? String(part) : current + "/" + part
                _ = try await client.makeDirectory(root: "home", path: current)
            }
        }

        while Date() < deadline {
            counter += 1
            let choice = Int.random(in: 0..<100, using: &random)
            do {
                switch choice {
                case 0..<40:
                    let directory = randomDirectory()
                    let path = directory + "/f\(Int.random(in: 0..<8, using: &random))"
                    try await ensureDirectories(directory)
                    let data = payload()
                    let local = scratch.appendingPathComponent("up-\(counter)")
                    try data.write(to: local)
                    defer { try? FileManager.default.removeItem(at: local) }
                    let existing = try? await client.stat(root: "home", path: path)
                    let entry = try await client.upload(root: "home", local: local, to: path, base: existing?.seq ?? 0)
                    if entry.size != Int64(data.count) { problem("upload size \(entry.size) != \(data.count) for \(path)") }
                    known[path] = hex(data)
                    expected.withLock { $0[path] = hex(data) }
                case 40..<50:
                    guard let path = known.keys.randomElement(using: &random) else { continue }
                    _ = try await client.delete(root: "home", path: path)
                    known[path] = nil
                    expected.withLock { $0[path] = nil }
                case 50..<58:
                    guard let path = known.keys.randomElement(using: &random) else { continue }
                    let target = (path.split(separator: "/").dropLast().joined(separator: "/")) + "/m\(counter)"
                    _ = try await client.move(root: "home", from: path, to: target)
                    known[target] = known[path]
                    known[path] = nil
                    expected.withLock {
                        $0[target] = $0[path]
                        $0[path] = nil
                    }
                case 58..<72:
                    let directory = randomDirectory()
                    let path = directory + "/e\(Int.random(in: 0..<6, using: &random))"
                    try await ensureDirectories(directory)
                    let data = payload()
                    try data.write(to: harness.root.appendingPathComponent(path))
                    known[path] = hex(data)
                    expected.withLock { $0[path] = hex(data) }
                case 72..<80:
                    guard let path = known.keys.randomElement(using: &random) else { continue }
                    try FileManager.default.removeItem(at: harness.root.appendingPathComponent(path))
                    known[path] = nil
                    expected.withLock { $0[path] = nil }
                case 80..<90:
                    guard let path = known.keys.randomElement(using: &random), let digest = known[path] else { continue }
                    let destination = scratch.appendingPathComponent("down-\(counter)")
                    defer { try? FileManager.default.removeItem(at: destination) }
                    _ = try await client.download(root: "home", path: path, to: destination)
                    if hex(try Data(contentsOf: destination)) != digest { problem("download of \(path) differs from what was written") }
                case 90..<95:
                    let shared = "shared/s\(Int.random(in: 0..<3, using: &random))"
                    _ = try? await client.makeDirectory(root: "home", path: "shared")
                    let data = payload()
                    let local = scratch.appendingPathComponent("sh-\(counter)")
                    try data.write(to: local)
                    defer { try? FileManager.default.removeItem(at: local) }
                    let existing = try? await client.stat(root: "home", path: shared)
                    do {
                        _ = try await client.upload(root: "home", local: local, to: shared, base: existing?.seq ?? 0)
                    } catch let error as ClientError where error.code == "conflict" {
                        continue
                    }
                default:
                    try await ensureDirectories(base)
                    let listing = try await client.list(root: "home", path: base)
                    for entry in listing where entry.kind == .file && known[entry.path] == nil && !entry.path.contains("(conflicted") {
                        problem("listing shows an untracked file \(entry.path)")
                    }
                }
            } catch {
                problem("\(error) during op \(choice)")
            }
        }
    }

    static func snapshotDisk(_ root: URL) throws -> [String: Snapshot] {
        var result: [String: Snapshot] = [:]
        let base = root.path + "/"
        guard let walker = FileManager.default.enumerator(atPath: root.path) else { return result }
        for case let relative as String in walker {
            if relative == ".tailbox" || relative.hasPrefix(".tailbox/") {
                walker.skipDescendants()
                continue
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: base + relative)
            if attributes[.type] as? FileAttributeType == .typeDirectory {
                result[relative] = Snapshot(kind: .directory, size: 0)
            } else {
                result[relative] = Snapshot(kind: .file, size: Int64(attributes[.size] as? UInt64 ?? 0))
            }
        }
        return result
    }

    static func diff(_ label: String, _ view: [String: Snapshot], against disk: [String: Snapshot]) -> [String] {
        var problems: [String] = []
        for (path, snapshot) in disk where view[path] != snapshot {
            problems.append("\(label): \(path) is \(snapshot) on disk but \(view[path].map(\.description) ?? "absent") in the feed")
        }
        for path in view.keys where disk[path] == nil { problems.append("\(label): \(path) is in the feed but not on disk") }
        return problems
    }

    static func replay(client: TailboxClient, from start: Int64) async throws -> [String: Snapshot] {
        var model: [String: Snapshot] = [:]
        var cookie = start
        while true {
            let page = try await client.changes(root: "home", since: cookie, limit: 500)
            for entry in page.changes {
                if entry.deleted { model[entry.path] = nil } else { model[entry.path] = Snapshot(kind: entry.kind, size: entry.kind == .file ? entry.size : 0) }
            }
            cookie = page.changes.last?.seq ?? cookie
            if !page.more { return model }
        }
    }

    static func settle(client: TailboxClient, harness: Harness) async throws {
        _ = try await harness.admin().rescan(root: "home")
        var lastHead: Int64 = -1
        var steady = 0
        for _ in 0..<600 {
            let page = try await client.changes(root: "home", since: 0, limit: 1)
            if page.complete, page.head == lastHead { steady += 1 } else { steady = 0 }
            lastHead = page.head
            if steady >= 6 { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw ClientError.local("the ledger never settled")
    }
}

/// Follows the change feed the way a syncing client would, from the first moment to the last.
actor Follower {
    let client: TailboxClient
    var model: [String: Snapshot] = [:]
    var cookie: Int64 = 0
    var incarnation: String?

    init(client: TailboxClient) {
        self.client = client
    }

    func run() async {
        while !Task.isCancelled {
            try? await catchUp()
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    func catchUp() async throws {
        while true {
            let page = try await client.changes(root: "home", since: cookie, limit: 200, incarnation: incarnation)
            incarnation = page.incarnation
            for entry in page.changes {
                if entry.deleted { model[entry.path] = nil } else { model[entry.path] = Snapshot(kind: entry.kind, size: entry.kind == .file ? entry.size : 0) }
            }
            cookie = page.changes.last?.seq ?? cookie
            if !page.more { return }
        }
    }
}
