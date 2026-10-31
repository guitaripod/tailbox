import ArgumentParser
import Foundation
import TailboxClient
import TailboxCore

struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ls", abstract: "List a remote folder.")

    @Flag(name: .short, help: "Show permissions, size, modified time and version.")
    var long = false

    @Argument(help: "peer:path")
    var address: String

    mutating func run() async throws {
        let long = long, address = address
        try await execute { context in
            let target = try remote(address)
            let entries = try await context.client(for: target).list(root: target.root, path: target.path)
            for entry in entries {
                let name = entryName(entry.path) + (entry.kind == .directory ? "/" : "")
                if long {
                    let size = entry.kind == .file ? humanSize(entry.size) : "-"
                    print("\(permissions(entry))  \(size.leftPadded(10))  \(timestamp(entry.mtimeNs))  v\(entry.seq)  \(name)")
                } else {
                    print(name)
                }
            }
        }
    }
}

struct Stat: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "stat", abstract: "Show one remote item.")

    @Argument(help: "peer:path")
    var address: String

    mutating func run() async throws {
        let address = address
        try await execute { context in
            let target = try remote(address)
            let entry = try await context.client(for: target).stat(root: target.root, path: target.path)
            print("path:     \(entry.path)")
            print("kind:     \(entry.kind.rawValue)\(entry.symlinkTarget.map { " -> \($0)" } ?? "")")
            print("size:     \(entry.size) (\(humanSize(entry.size)))")
            print("modified: \(timestamp(entry.mtimeNs))")
            print("mode:     \(String(entry.mode, radix: 8))")
            print("version:  \(entry.seq)")
        }
    }
}

struct Get: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get", abstract: "Copy a remote file or folder here. Interrupted copies resume."
    )

    @Flag(name: .shortAndLong, help: "Copy a folder and everything in it.")
    var recursive = false

    @Flag(help: "Compare checksums after copying.")
    var verify = false

    @Argument(help: "peer:path")
    var address: String

    @Argument(help: "Where to put it. Default: the current folder.")
    var destination: String?

    mutating func run() async throws {
        let recursive = recursive, verify = verify, address = address, destination = destination
        try await execute { context in
            let target = try remote(address)
            let client = try context.client(for: target)
            let entry = try await client.stat(root: target.root, path: target.path)
            var base = URL(fileURLWithPath: destination ?? ".")
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: base.path, isDirectory: &isDirectory)
            if exists, isDirectory.boolValue || destination == nil { base.appendPathComponent(target.name) }
            else if !exists, destination?.hasSuffix("/") == true { base.appendPathComponent(target.name) }
            if entry.kind == .directory {
                guard recursive else { throw ValidationError("\(target.description) is a folder; add -r to copy it.") }
                var tally = Tally()
                try await copyTree(client, target, to: base, verify: verify, tally: &tally)
                print("\(tally.copied) copied, \(tally.skipped) already up to date, \(humanSize(tally.bytes)).")
                if tally.failed > 0 { throw ExitCode.failure }
            } else {
                let line = ProgressLine(label: target.name, size: entry.size)
                _ = try await client.download(root: target.root, path: target.path, to: base, verify: verify) { line.update($0) }
                print(base.path)
            }
        }
    }

    struct Tally {
        var copied = 0
        var skipped = 0
        var failed = 0
        var bytes: Int64 = 0
    }

    func copyTree(_ client: TailboxClient, _ target: RemoteAddress, to base: URL, verify: Bool, tally: inout Tally) async throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        for entry in try await client.list(root: target.root, path: target.path) {
            let child = target.appending(entryName(entry.path))
            let local = base.appendingPathComponent(child.name)
            switch entry.kind {
            case .directory:
                try await copyTree(client, child, to: local, verify: verify, tally: &tally)
            case .symlink:
                tally.skipped += 1
            case .file:
                if let info = try? LocalFileInfo(local), info.size == entry.size, info.mtimeNs == entry.mtimeNs {
                    tally.skipped += 1
                    continue
                }
                do {
                    let line = ProgressLine(label: child.name, size: entry.size)
                    _ = try await client.download(root: child.root, path: child.path, to: local, verify: verify) { line.update($0) }
                    tally.copied += 1
                    tally.bytes += entry.size
                } catch let error as ClientError {
                    tally.failed += 1
                    report("tailbox: \(child.description): \(error)")
                }
            }
        }
    }
}

struct Put: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "put", abstract: "Copy a local file or folder to a peer. Interrupted copies resume; a clash keeps both versions."
    )

    @Flag(name: .shortAndLong, help: "Copy a folder and everything in it.")
    var recursive = false

    @Flag(help: "Replace the remote file even if it changed since you last saw it.")
    var force = false

    @Argument(help: "A local file or folder.")
    var source: String

    @Argument(help: "peer:path. A path ending in / or naming a folder puts the item inside it.")
    var address: String

    mutating func run() async throws {
        let recursive = recursive, force = force, source = source, address = address
        try await execute { context in
            let target = try remote(address)
            let client = try context.client(for: target)
            let local = URL(fileURLWithPath: source)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: local.path, isDirectory: &isDirectory) else {
                throw ValidationError("\(source) does not exist.")
            }
            var destination = target
            let existing = try? await client.stat(root: target.root, path: target.path)
            if existing?.kind == .directory || address.hasSuffix("/") || target.path.isEmpty {
                destination = target.appending(local.lastPathComponent)
            }
            var tally = Get.Tally()
            if isDirectory.boolValue {
                guard recursive else { throw ValidationError("\(source) is a folder; add -r to copy it.") }
                try await sendTree(client, local, destination, force: force, tally: &tally)
                print("\(tally.copied) copied, \(tally.skipped) skipped, \(tally.failed) failed, \(humanSize(tally.bytes)).")
                if tally.failed > 0 { throw ExitCode.failure }
            } else {
                _ = try await sendFile(client, local, destination, force: force, tally: &tally)
                print(destination.description)
            }
        }
    }

    func sendFile(_ client: TailboxClient, _ local: URL, _ destination: RemoteAddress, force: Bool, tally: inout Get.Tally) async throws -> Entry? {
        let info = try LocalFileInfo(local)
        var base: Int64 = force ? -1 : 0
        if let remote = try? await client.stat(root: destination.root, path: destination.path), remote.kind == .file {
            if remote.size == info.size, remote.mtimeNs == info.mtimeNs {
                tally.skipped += 1
                return remote
            }
            base = force ? -1 : remote.seq
        }
        let line = ProgressLine(label: local.lastPathComponent, size: info.size)
        do {
            let entry = try await client.upload(root: destination.root, local: local, to: destination.path, base: base) { line.update($0) }
            tally.copied += 1
            tally.bytes += info.size
            return entry
        } catch let error as ClientError where error.code == "conflict" {
            report("tailbox: \(destination.description) changed on \(destination.peer); your version was kept as \(error.body?.conflictPath ?? "a copy") beside it.")
            tally.copied += 1
            return nil
        }
    }

    func sendTree(_ client: TailboxClient, _ local: URL, _ destination: RemoteAddress, force: Bool, tally: inout Get.Tally) async throws {
        _ = try await client.makeDirectory(root: destination.root, path: destination.path)
        let names = try FileManager.default.contentsOfDirectory(atPath: local.path).sorted()
        for name in names {
            let item = local.appendingPathComponent(name)
            let child = destination.appending(name)
            let kind = (try? FileManager.default.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType) ?? nil
            if kind == .typeDirectory {
                try await sendTree(client, item, child, force: force, tally: &tally)
            } else if kind == .typeRegular {
                do {
                    _ = try await sendFile(client, item, child, force: force, tally: &tally)
                } catch let error as ClientError {
                    tally.failed += 1
                    report("tailbox: \(child.description): \(error)")
                }
            } else {
                tally.skipped += 1
            }
        }
    }
}

struct Cat: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cat", abstract: "Print a remote file.")

    @Argument(help: "peer:path")
    var address: String

    mutating func run() async throws {
        let address = address
        try await execute { context in
            let target = try remote(address)
            try await context.client(for: target).cat(root: target.root, path: target.path, to: .standardOutput)
        }
    }
}

struct MakeDirectory: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mkdir", abstract: "Create a remote folder.")

    @Argument(help: "peer:path")
    var address: String

    mutating func run() async throws {
        let address = address
        try await execute { context in
            let target = try remote(address)
            _ = try await context.client(for: target).makeDirectory(root: target.root, path: target.path)
        }
    }
}

struct Remove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rm", abstract: "Delete a remote file or folder. It goes to the peer's trash for 30 days."
    )

    @Argument(help: "peer:path")
    var address: String

    mutating func run() async throws {
        let address = address
        try await execute { context in
            let target = try remote(address)
            _ = try await context.client(for: target).delete(root: target.root, path: target.path)
        }
    }
}

struct Move: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mv", abstract: "Rename or move within one peer.")

    @Argument(help: "peer:from")
    var from: String

    @Argument(help: "peer:to")
    var to: String

    mutating func run() async throws {
        let from = from, to = to
        try await execute { context in
            let source = try remote(from)
            let destination = try remote(to)
            guard source.peer == destination.peer, source.root == destination.root else {
                throw ValidationError("mv works inside one peer and root; use get and put to move between machines.")
            }
            _ = try await context.client(for: source).move(root: source.root, from: source.path, to: destination.path)
        }
    }
}

struct Hash: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "hash", abstract: "SHA-256 of a remote file.")

    @Argument(help: "peer:path")
    var address: String

    mutating func run() async throws {
        let address = address
        try await execute { context in
            let target = try remote(address)
            let reply = try await context.client(for: target).hash(root: target.root, path: target.path)
            print("\(reply.sha256)  \(target.name)")
        }
    }
}

struct LocalFileInfo {
    let size: Int64
    let mtimeNs: Int64

    init(_ url: URL) throws {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw ClientError.local("Cannot read \(url.path).") }
        size = Int64(info.st_size)
        #if canImport(Darwin)
        mtimeNs = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        #else
        mtimeNs = Int64(info.st_mtim.tv_sec) * 1_000_000_000 + Int64(info.st_mtim.tv_nsec)
        #endif
    }
}

extension String {
    func leftPadded(_ width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}

func entryName(_ path: String) -> String {
    path.split(separator: "/").last.map(String.init) ?? path
}
