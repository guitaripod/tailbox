import Foundation
import Testing

@testable import TailboxCore

@Suite struct LedgerTests {
    private func observed(_ name: String) -> LedgerChange {
        .seen(Observed(path: path(name), kind: .file, size: 1, mtimeNs: 1, mode: 0o644, inode: 1))
    }

    @Test func pruningKeepsOnlyTheNewestTombstonesAndRaisesTheFloor() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let ledger = try Ledger(url: sandbox.state.appendingPathComponent("l.sqlite"))
        try ledger.adopt(markerID: "m", rootID: "r")
        let names = (0..<50).map { "f\($0)" }
        try ledger.apply(names.map(observed) + [observed("keep")])
        try ledger.apply(names.map { .gone(path($0)) })
        let head = try ledger.head()

        #expect(try ledger.pruneTombstones(limit: 10, batch: 7) == 40)
        let page = try ledger.changes(since: head - 10, limit: 100)
        #expect(page.changes.count == 10 && page.changes.allSatisfy(\.deleted))
        #expect(throws: LedgerError.cookieExpired(floor: head - 10)) { try ledger.changes(since: head - 11, limit: 10) }
        #expect(try ledger.changes(since: 0, limit: 100).changes.map(\.path) == ["keep"])
        #expect(try ledger.pruneTombstones(limit: 10) == 0)
    }

    @Test func pruningDropsTombstonesPastRetentionAndGivesPagesBack() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let ledger = try Ledger(url: sandbox.state.appendingPathComponent("l.sqlite"))
        try ledger.adopt(markerID: "m", rootID: "r")
        let names = (0..<20_000).map { "a-fairly-long-name-to-fill-pages-\($0)" }
        try ledger.apply(names.map(observed))
        let old = Date().addingTimeInterval(-Ledger.tombstoneRetention - 60)
        try ledger.apply(names.map { .gone(path($0)) }, now: old)
        let before = try ledger.pageCounts().total

        #expect(try ledger.pruneTombstones() == names.count)
        let after = try ledger.pageCounts()
        #expect(after.free == 0)
        #expect(after.total * 4 < before)
    }
}
