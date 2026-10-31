import Foundation
import Testing

@testable import TailboxCore

@Suite struct SafeRootTests {
    @Test func neverFollowsSymlinksOutOfTheRoot() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let outside = sandbox.base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "secret".write(to: outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: sandbox.root.appendingPathComponent("link"), withDestinationURL: outside)
        let safe = try SafeRoot(path: sandbox.root.path)

        #expect(throws: FSError.self) { try safe.openDirectory(path("link")) }
        #expect(throws: FSError.self) { try safe.openFile(path("link/secret.txt")) }
        let facts = try #require(try safe.facts(path("link")))
        #expect(facts.kind == .symlink)
        #expect(facts.symlinkTarget == outside.path)
        #expect(try safe.facts(path("link/secret.txt")) == nil)
    }

    @Test func refusesNonRegularFiles() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try FileManager.default.createDirectory(at: sandbox.root.appendingPathComponent("d"), withIntermediateDirectories: true)
        let safe = try SafeRoot(path: sandbox.root.path)
        #expect(throws: FSError.self) { try safe.openFile(path("d")) }
    }

    #if !canImport(Darwin)
    @Test func listsWithoutDroppingUndecodableNames() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("good.txt")
        let bad = sandbox.root.path + "/bad-\u{1}"
        let raw: [UInt8] = Array(sandbox.root.path.utf8) + Array("/bad-".utf8) + [0xFF, 0xFE, 0]
        let descriptor = raw.withUnsafeBufferPointer { open(UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: CChar.self), O_CREAT | O_WRONLY, 0o644) }
        #expect(descriptor >= 0)
        close(descriptor)
        _ = bad
        let safe = try SafeRoot(path: sandbox.root.path)
        let (listing, _) = try safe.list(.root)
        #expect(listing.items.map(\.name) == ["good.txt"])
        #expect(listing.skippedNames == 1)
    }
    #endif
}
