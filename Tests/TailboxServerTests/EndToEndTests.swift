import AsyncHTTPClient
import Crypto
import Foundation
import NIOCore
import Testing

@testable import TailboxClient
@testable import TailboxCore
@testable import TailboxServer

@Suite(.serialized) struct EndToEndTests {
    @Test func enrolledDeviceBrowsesAndDownloads() async throws {
        let harness = try Harness()
        try harness.write("docs/readme.txt", "hello from the origin")
        try await harness.start()
        let client = try await harness.enrolled()

        let roots = try await client.roots()
        #expect(roots.map(\.id) == ["home"] && roots[0].state == .ready)
        let entries = try await client.list(root: "home", path: "docs")
        #expect(entries.map(\.path) == ["docs/readme.txt"])

        let destination = harness.base.appendingPathComponent("out/readme.txt")
        let entry = try await client.download(root: "home", path: "docs/readme.txt", to: destination, verify: true)
        #expect(entry.size == 21)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "hello from the origin")
        let siblings = try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
        #expect(siblings == ["readme.txt"])
        await harness.stop()
    }

    @Test func uploadsLargeFilesInChunksAndVerifiesThem() async throws {
        let harness = try Harness()
        try await harness.start()
        let client = try await harness.enrolled()
        let local = harness.base.appendingPathComponent("big.bin")
        var generator = SystemRandomNumberGenerator()
        let data = Data((0..<(20 * 1024 * 1024 + 123)).map { _ in UInt8.random(in: 0...255, using: &generator) })
        try data.write(to: local)

        let progress = LockedBox<Int64>(0)
        let entry = try await client.upload(root: "home", local: local, to: "big.bin", base: 0) { update in progress.withLock { $0 = update.done } }
        #expect(entry.size == Int64(data.count))
        #expect(progress.withLock { $0 } == Int64(data.count))
        let stored = try Data(contentsOf: harness.root.appendingPathComponent("big.bin"))
        #expect(SHA256.hash(data: stored) == SHA256.hash(data: data))
        let remote = try await client.hash(root: "home", path: "big.bin")
        #expect(remote.sha256 == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())

        let back = harness.base.appendingPathComponent("back.bin")
        _ = try await client.download(root: "home", path: "big.bin", to: back)
        #expect(SHA256.hash(data: try Data(contentsOf: back)) == SHA256.hash(data: data))
        await harness.stop()
    }

    @Test func emptyFilesRoundTrip() async throws {
        let harness = try Harness()
        try await harness.start()
        let client = try await harness.enrolled()
        let local = harness.base.appendingPathComponent("empty")
        try Data().write(to: local)
        let entry = try await client.upload(root: "home", local: local, to: "empty", base: 0)
        #expect(entry.size == 0)
        let back = harness.base.appendingPathComponent("empty.back")
        _ = try await client.download(root: "home", path: "empty", to: back)
        #expect(try Data(contentsOf: back).isEmpty)
        await harness.stop()
    }

    @Test func conflictsKeepBothVersionsAndReportThePath() async throws {
        let harness = try Harness()
        try harness.write("doc.txt", "origin v1")
        try await harness.start()
        let client = try await harness.enrolled(as: "laptop")
        let seen = try await client.stat(root: "home", path: "doc.txt")
        try harness.write("doc.txt", "origin v2, edited meanwhile")

        let local = harness.base.appendingPathComponent("doc.txt")
        try "laptop edit".write(to: local, atomically: true, encoding: .utf8)
        do {
            _ = try await client.upload(root: "home", local: local, to: "doc.txt", base: seen.seq)
            Issue.record("expected a conflict")
        } catch let error as ClientError {
            #expect(error.code == "conflict")
            let copy = try #require(error.body?.conflictPath)
            #expect(copy.hasPrefix("doc (conflicted copy from laptop "))
            #expect(try String(contentsOf: harness.root.appendingPathComponent(copy), encoding: .utf8) == "laptop edit")
        }
        #expect(try String(contentsOf: harness.root.appendingPathComponent("doc.txt"), encoding: .utf8) == "origin v2, edited meanwhile")
        await harness.stop()
    }

    @Test func namespaceOperations() async throws {
        let harness = try Harness()
        try harness.write("a.txt", "A")
        try await harness.start()
        let client = try await harness.enrolled()
        _ = try await client.makeDirectory(root: "home", path: "folder")
        let moved = try await client.move(root: "home", from: "a.txt", to: "folder/a.txt")
        #expect(moved.path == "folder/a.txt")
        let gone = try await client.delete(root: "home", path: "folder/a.txt")
        #expect(gone.deleted)
        #expect(!FileManager.default.fileExists(atPath: harness.root.appendingPathComponent("folder/a.txt").path))
        do {
            _ = try await client.stat(root: "home", path: "folder/a.txt")
            Issue.record("expected not_found")
        } catch let error as ClientError {
            #expect(error.code == "not_found")
        }
        await harness.stop()
    }

    @Test func changeFeedReachesClients() async throws {
        let harness = try Harness()
        try harness.write("one.txt", "1")
        try await harness.start()
        let client = try await harness.enrolled()
        let first = try await client.changes(root: "home", since: 0)
        #expect(first.changes.map(\.path) == ["one.txt"] && first.complete)

        try harness.write("two.txt", "2")
        var seen: [String] = []
        for _ in 0..<80 {
            let next = try await client.changes(root: "home", since: first.head, incarnation: first.incarnation)
            seen = next.changes.map(\.path)
            if seen.contains("two.txt") { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(seen.contains("two.txt"))
        await harness.stop()
    }

    @Test func refusesTheUnenrolledAndTheDangerous() async throws {
        let harness = try Harness()
        try await harness.start()
        let stranger = TailboxClient(peer: Peer(name: "x", host: "127.0.0.1:\(harness.port)", token: "nope"), http: harness.http)
        do {
            _ = try await stranger.roots()
            Issue.record("expected unauthorized")
        } catch let error as ClientError {
            #expect(error.code == "unauthorized")
        }
        let client = try await harness.enrolled()
        for bad in ["../etc/passwd", "a/../../b", "/etc/passwd", ".tailbox/root.json"] {
            do {
                _ = try await client.stat(root: "home", path: bad)
                Issue.record("expected \(bad) to be refused")
            } catch let error as ClientError {
                #expect(error.code == "invalid_path")
            }
        }
        do {
            _ = try await client.invite()
            Issue.record("a device token must not reach admin routes")
        } catch let error as ClientError {
            #expect(error.code == "admin_only")
        }
        await harness.stop()
    }

    @Test func browsersAndForeignHostNamesAreRefused() async throws {
        let harness = try Harness()
        try await harness.start()
        let client = try await harness.enrolled()
        var withOrigin = HTTPClientRequest(url: "http://127.0.0.1:\(harness.port)/tailbox/v1/roots")
        withOrigin.headers.add(name: "Authorization", value: "Bearer \(client.peer.token)")
        withOrigin.headers.add(name: "Origin", value: "https://evil.example")
        let first = try await harness.http.execute(withOrigin, timeout: .seconds(5))
        #expect(first.status.code == 403)

        var rebinding = HTTPClientRequest(url: "http://127.0.0.1:\(harness.port)/tailbox/v1/roots")
        rebinding.headers.replaceOrAdd(name: "Host", value: "evil.example.com")
        rebinding.headers.add(name: "Authorization", value: "Bearer \(client.peer.token)")
        let second = try await harness.http.execute(rebinding, timeout: .seconds(5))
        #expect(second.status.code == 403)
        await harness.stop()
    }

    @Test func wrongEnrolmentCodesAreThrottled() async throws {
        let harness = try Harness()
        try await harness.start()
        var codes: [String] = []
        for _ in 0..<7 {
            do {
                _ = try await TailboxClient.enroll(name: "x", host: "127.0.0.1:\(harness.port)", code: "AAAA-AAAA", deviceName: "d", http: harness.http)
            } catch let error as ClientError {
                codes.append(error.code ?? "?")
            }
        }
        #expect(codes.prefix(5).allSatisfy { $0 == "invalid_code" })
        #expect(codes.suffix(2).allSatisfy { $0 == "throttled" })
        await harness.stop()
    }

    @Test func rangeRequestsAndConditionalReads() async throws {
        let harness = try Harness()
        try harness.write("r.txt", "0123456789")
        try await harness.start()
        let client = try await harness.enrolled()
        let entry = try await client.stat(root: "home", path: "r.txt")
        var request = client.request(.GET, client.url("roots/home/content", [("path", "r.txt")]), headers: [("Range", "bytes=3-6")])
        var response = try await harness.http.execute(request, timeout: .seconds(5))
        #expect(response.status.code == 206)
        #expect(String(buffer: try await response.body.collect(upTo: 1024)) == "3456")

        request = client.request(.GET, client.url("roots/home/content", [("path", "r.txt")]), headers: [("If-Match", "\"\(entry.seq + 5)\"")])
        response = try await harness.http.execute(request, timeout: .seconds(5))
        #expect(response.status.code == 412)
        request = client.request(.GET, client.url("roots/home/content", [("path", "r.txt")]), headers: [("Range", "bytes=50-60")])
        response = try await harness.http.execute(request, timeout: .seconds(5))
        #expect(response.status.code == 416)
        await harness.stop()
    }
}
