import Foundation
import Testing

@testable import TailboxCore

@Suite struct WriteTests {
    @Test func uploadsLandAtomicallyWithTheirContent() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("dir/placeholder")
        let engine = await sandbox.engine()
        let outcome = try await upload(engine, to: "dir/new.txt", text: "payload")
        guard case .committed(let entry) = outcome else { Issue.record("expected commit"); return }
        #expect(entry.size == 7 && entry.path == "dir/new.txt")
        #expect(try sandbox.read("dir/new.txt") == "payload")
        let parts = try FileManager.default.contentsOfDirectory(atPath: sandbox.root.appendingPathComponent("dir").path)
        #expect(!parts.contains { $0.hasPrefix(".tailbox-part-") })
    }

    @Test func chunkedUploadResumesAfterAnInterruption() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let engine = await sandbox.engine()
        let id = UUID().uuidString.lowercased()
        let bytes = Array("0123456789abcdef".utf8)

        guard case .session(let first) = try await engine.beginUpload(path: path("big.bin"), id: id, length: 16, offset: 0) else { return }
        try bytes[0..<6].withUnsafeBytes { try first.append($0) }
        let partial = try await engine.finishUpload(first, commit: CommitRequest(base: 0, device: "mac"))
        guard case .partial(let offset) = partial else { Issue.record("expected partial"); return }
        #expect(offset == 6)

        await #expect(throws: EngineError.offsetMismatch(6)) { try await engine.beginUpload(path: path("big.bin"), id: id, length: 16, offset: 0) }

        guard case .session(let second) = try await engine.beginUpload(path: path("big.bin"), id: id, length: 16, offset: 6) else { return }
        try bytes[6..<16].withUnsafeBytes { try second.append($0) }
        guard case .committed = try await engine.finishUpload(second, commit: CommitRequest(base: 0, device: "mac")) else {
            Issue.record("expected commit")
            return
        }
        #expect(try sandbox.read("big.bin") == "0123456789abcdef")
    }

    @Test func aRetriedLastChunkAnswersFromTheRecordNotAConflict() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let engine = await sandbox.engine()
        let id = UUID().uuidString.lowercased()
        _ = try await upload(engine, to: "a.txt", text: "once", id: id)
        guard case .completed(let entry, let conflict) = try await engine.beginUpload(path: path("a.txt"), id: id, length: 4, offset: 0) else {
            Issue.record("expected the recorded result")
            return
        }
        #expect(entry.size == 4 && conflict == nil)
    }

    @Test func aStaleBaseKeepsBothVersions() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("doc.txt", "original")
        let engine = await sandbox.engine()
        let seen = try await engine.stat(path("doc.txt"))

        try sandbox.write("doc.txt", "edited on the origin")
        let outcome = try await upload(engine, to: "doc.txt", text: "edited remotely", base: seen.seq)
        guard case .conflicted(let current, let conflictPath, let copy) = outcome else { Issue.record("expected conflict"); return }
        #expect(current?.size == 20)
        #expect(conflictPath.hasPrefix("doc (conflicted copy from mac "))
        #expect(conflictPath.hasSuffix(").txt"))
        #expect(copy.size == 15)
        #expect(try sandbox.read("doc.txt") == "edited on the origin")
        #expect(try sandbox.read(conflictPath) == "edited remotely")
    }

    @Test func creatingOverAnExistingFileConflictsUnlessForced() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("a.txt", "mine")
        let engine = await sandbox.engine()
        guard case .conflicted = try await upload(engine, to: "a.txt", text: "theirs", base: 0) else {
            Issue.record("expected conflict")
            return
        }
        guard case .committed = try await upload(engine, to: "a.txt", text: "forced", base: -1) else {
            Issue.record("expected forced commit")
            return
        }
        #expect(try sandbox.read("a.txt") == "forced")
    }

    @Test func aMatchingBaseReplacesTheFile() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("a.txt", "v1")
        let engine = await sandbox.engine()
        let seen = try await engine.stat(path("a.txt"))
        guard case .committed(let entry) = try await upload(engine, to: "a.txt", text: "v2!", base: seen.seq) else {
            Issue.record("expected commit")
            return
        }
        #expect(entry.seq > seen.seq && entry.size == 3)
    }

    @Test func uploadRefusesMissingParentsHiddenNamesAndDirectories() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("dir/x")
        let engine = await sandbox.engine()
        await #expect(throws: EngineError.parentMissing) { try await engine.beginUpload(path: path("nope/a.txt"), id: "aa", length: 1, offset: 0) }
        await #expect(throws: EngineError.self) { try await engine.beginUpload(path: path(".DS_Store"), id: "ab", length: 1, offset: 0) }
        await #expect(throws: EngineError.isDirectory) { try await engine.beginUpload(path: path("dir"), id: "ac", length: 1, offset: 0) }
        await #expect(throws: EngineError.self) { try await engine.beginUpload(path: path("a.txt"), id: "../x", length: 1, offset: 0) }
    }

    @Test func deleteMovesToTrashAndNeverUnlinks() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("keep/old.txt", "precious")
        let engine = await sandbox.engine()
        let tombstone = try await engine.moveToTrash(path("keep/old.txt"), base: nil)
        #expect(tombstone.deleted)
        #expect(!sandbox.exists("keep/old.txt"))
        let stamps = try FileManager.default.contentsOfDirectory(atPath: sandbox.root.appendingPathComponent(".tailbox/trash").path)
        #expect(stamps.count == 1)
        #expect(try sandbox.read(".tailbox/trash/\(stamps[0])/keep/old.txt") == "precious")
        await #expect(throws: EngineError.notFound) { try await engine.stat(path("keep/old.txt")) }
    }

    @Test func deleteWithAStaleBaseIsRefused() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("a.txt", "v1")
        let engine = await sandbox.engine()
        let seen = try await engine.stat(path("a.txt"))
        try sandbox.write("a.txt", "v2 changed")
        await #expect(throws: EngineError.self) { try await engine.moveToTrash(path("a.txt"), base: seen.seq) }
        #expect(sandbox.exists("a.txt"))
    }

    @Test func movesNeverReplace() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("a.txt", "A")
        try sandbox.write("b.txt", "B")
        try sandbox.write("tree/inner/c.txt", "C")
        let engine = await sandbox.engine()
        await #expect(throws: EngineError.exists) { try await engine.move(from: path("a.txt"), to: path("b.txt"), base: nil) }
        #expect(try sandbox.read("b.txt") == "B")

        let moved = try await engine.move(from: path("a.txt"), to: path("renamed.txt"), base: nil)
        #expect(moved.path == "renamed.txt")
        _ = try await engine.move(from: path("tree"), to: path("forest"), base: nil)
        await engine.settle()
        #expect(try await engine.stat(path("forest/inner/c.txt")).size == 1)
        await #expect(throws: EngineError.notFound) { try await engine.stat(path("tree/inner/c.txt")) }
        await #expect(throws: EngineError.self) { try await engine.move(from: path("forest"), to: path("forest/inner/x"), base: nil) }
    }

    @Test func makeDirectoryIsIdempotent() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        let engine = await sandbox.engine()
        let first = try await engine.makeDirectory(path("d"))
        let second = try await engine.makeDirectory(path("d"))
        #expect(first.seq == second.seq && first.kind == .directory)
        try sandbox.write("f.txt")
        await #expect(throws: EngineError.exists) { try await engine.makeDirectory(path("f.txt")) }
        await #expect(throws: EngineError.parentMissing) { try await engine.makeDirectory(path("x/y")) }
    }

    @Test func hashesAreCachedUntilTheFileChanges() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanup() }
        try sandbox.write("a.txt", "abc")
        let engine = await sandbox.engine()
        let handle = try await engine.openForRead(path("a.txt"))
        let hex = try Hashing.sha256(descriptor: handle.descriptor)
        #expect(hex == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        await engine.recordHash(hex, for: handle.entry)
        #expect(try await engine.stat(path("a.txt")).sha256 == hex)
        try sandbox.write("a.txt", "abcd")
        #expect(try await engine.stat(path("a.txt")).sha256 == nil)
    }
}
