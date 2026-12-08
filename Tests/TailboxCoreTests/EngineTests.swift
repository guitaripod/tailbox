import Foundation
import Testing

@testable import TailboxCore

@Suite struct EngineTests {
    @Test func scansAndHonoursIgnoreRules() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("docs/a.txt")
        try sandbox.write("docs/sub/b.txt")
        try sandbox.write("proj/Cargo.toml")
        try sandbox.write("proj/target/debug/x")
        try sandbox.write("plain/target/keep.txt")
        try sandbox.write("node_modules/y")
        try sandbox.write(".DS_Store")
        let engine = await sandbox.engine()

        let state = await engine.state
        #expect(state == .ready)
        let top = try await engine.list(.root).map(\.path)
        #expect(top.contains("docs") && top.contains("proj") && top.contains("plain"))
        #expect(!top.contains("node_modules") && !top.contains(".DS_Store") && !top.contains(".tailbox"))
        #expect(try await engine.list(path("proj")).map(\.path) == ["proj/Cargo.toml"])
        #expect(try await engine.list(path("plain/target")).map(\.path) == ["plain/target/keep.txt"])
        await #expect(throws: EngineError.notFound) { try await engine.stat(path("proj/target/debug/x")) }
        await #expect(throws: EngineError.notFound) { try await engine.list(path("node_modules")) }
    }

    @Test func xcodeBuildOutputIsHidden() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("app/App.xcodeproj/project.pbxproj")
        try sandbox.write("app/build/Logs/x")
        try sandbox.write("gen/project.yml")
        try sandbox.write("gen/build/y")
        try sandbox.write("site/build/index.html")
        try sandbox.write("t/Test.xcresult/Data/z")
        let engine = await sandbox.engine()
        #expect(try await engine.list(path("app")).map(\.path) == ["app/App.xcodeproj"])
        #expect(try await engine.list(path("gen")).map(\.path) == ["gen/project.yml"])
        #expect(try await engine.list(path("site/build")).map(\.path) == ["site/build/index.html"])
        #expect(try await engine.list(path("t")).isEmpty)
    }

    @Test func changeFeedCarriesCreatesEditsAndDeletes() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("a.txt", "one")
        let engine = await sandbox.engine()
        let first = try await engine.changes(since: 0, limit: 100)
        #expect(first.changes.map(\.path) == ["a.txt"])
        #expect(first.complete)

        try sandbox.write("a.txt", "longer text")
        try sandbox.write("b.txt")
        await engine.markDirty(.root)
        await engine.settle()
        let second = try await engine.changes(since: first.head, limit: 100)
        #expect(Set(second.changes.map(\.path)) == ["a.txt", "b.txt"])
        #expect(second.changes.allSatisfy { $0.seq > first.head })

        try FileManager.default.removeItem(at: sandbox.root.appendingPathComponent("a.txt"))
        await engine.markDirty(.root)
        await engine.settle()
        let third = try await engine.changes(since: second.head, limit: 100)
        #expect(third.changes.map(\.path) == ["a.txt"])
        #expect(third.changes[0].deleted)
        let fromZero = try await engine.changes(since: 0, limit: 100)
        #expect(fromZero.changes.map(\.path) == ["b.txt"])
    }

    @Test func pagesEveryRowExactlyOnce() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        for index in 0..<25 { try sandbox.write("f\(index).txt") }
        let engine = await sandbox.engine()
        var cookie: Int64 = 0
        var seen: [String] = []
        while true {
            let page = try await engine.changes(since: cookie, limit: 7)
            seen += page.changes.map(\.path)
            cookie = page.changes.last?.seq ?? cookie
            if !page.more { break }
        }
        #expect(seen.count == 25 && Set(seen).count == 25)
    }

    @Test func rejectsCookiesFromTheFuture() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("a.txt")
        let engine = await sandbox.engine()
        await #expect(throws: EngineError.cookieAhead(head: 1)) { try await engine.changes(since: 99, limit: 10) }
    }

    @Test func listSeesNewFilesImmediately() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let engine = await sandbox.engine()
        try sandbox.write("fresh.txt")
        #expect(try await engine.list(.root).map(\.path) == ["fresh.txt"])
        try FileManager.default.removeItem(at: sandbox.root.appendingPathComponent("fresh.txt"))
        #expect(try await engine.list(.root).isEmpty)
    }

    @Test func precomposedAndDecomposedNamesAreTwoFiles() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        #if canImport(Glibc)
        try sandbox.write("caf\u{e9}.txt", "composed")
        try sandbox.write("cafe\u{301}.txt", "decomposed")
        let engine = await sandbox.engine()
        let names = try await engine.list(.root).map(\.path)
        #expect(names.count == 2)
        #expect(try await engine.stat(path("caf\u{e9}.txt")).size == 8)
        #expect(try await engine.stat(path("cafe\u{301}.txt")).size == 10)
        #endif
    }

    @Test func anEmptyRootThatLostItsMarkerIsUnavailableNotDeleted() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("keep/me.txt")
        let first = await sandbox.engine()
        let head = try await first.changes(since: 0, limit: 10).head
        await first.stop()

        try FileManager.default.removeItem(at: sandbox.root.appendingPathComponent("keep"))
        try FileManager.default.removeItem(at: sandbox.root.appendingPathComponent(".tailbox"))
        let second = await sandbox.engine()
        let state = await second.state
        #expect(state == .unavailable)
        await #expect(throws: EngineError.self) { try await second.list(.root) }
        #expect(head > 0)
    }

    @Test func aRootThatLosesItsMarkerWhileRunningStopsServing() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("a.txt")
        let engine = await sandbox.engine()
        try FileManager.default.removeItem(at: sandbox.root.appendingPathComponent(".tailbox"))
        try FileManager.default.removeItem(at: sandbox.root.appendingPathComponent("a.txt"))
        try await Task.sleep(for: .milliseconds(1100))
        await #expect(throws: EngineError.self) { try await engine.list(.root) }
        let state = await engine.state
        #expect(state == .unavailable)
    }

    @Test func aRestartKeepsTheLedgerAndItsIncarnation() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("a.txt")
        let first = await sandbox.engine()
        let before = try await first.changes(since: 0, limit: 10)
        await first.stop()
        let second = await sandbox.engine()
        let after = try await second.changes(since: 0, limit: 10)
        #expect(after.incarnation == before.incarnation)
        #expect(after.head == before.head)
    }
}
