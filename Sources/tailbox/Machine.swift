import ArgumentParser
import Foundation
import TailboxClient
import TailboxCore

struct Join: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "join", abstract: "Enroll this device with another machine using the code its `tailbox invite` printed."
    )

    @Argument(help: "A short name for the peer, like mac or arch. You will write it before the colon.")
    var name: String

    @Argument(help: "The peer's tailnet name or IP, optionally with :port.")
    var host: String

    @Argument(help: "The code from `tailbox invite` on that machine.")
    var code: String

    mutating func run() async throws {
        let name = name, host = host, code = code
        guard RootConfig.isValidID(name) else { throw ValidationError("A peer name uses lowercase letters, digits, - and _.") }
        try await execute { context in
            let peer = try await TailboxClient.enroll(name: name, host: host, code: code, deviceName: machineName(), http: context.http)
            var book = try context.book()
            book.upsert(peer)
            try book.save(to: context.paths.peersFile)
            let client = TailboxClient(peer: peer, http: context.http)
            let roots = try await client.roots()
            print("Enrolled with \(peer.machine ?? name) as \"\(name)\". Roots: \(roots.map(\.id).joined(separator: ", ")).")
        }
    }
}

struct Peers: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "peers", abstract: "List the machines this device is enrolled with.")

    mutating func run() async throws {
        try await execute { context in
            let book = try context.book()
            if book.peers.isEmpty { print("No peers yet. Run `tailbox invite` on another machine, then `tailbox join` here.") }
            for peer in book.peers { print("\(peer.name)\t\(peer.authority)\t\(peer.machine ?? "")") }
        }
    }
}

struct Forget: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "forget", abstract: "Remove a peer from this device.")

    @Argument(help: "The peer's name.")
    var name: String

    mutating func run() async throws {
        let name = name
        try await execute { context in
            var book = try context.book()
            _ = try book.peer(named: name)
            book.peers.removeAll { $0.name == name }
            try book.save(to: context.paths.peersFile)
        }
    }
}

struct Invite: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Print a one-time code that lets another of your devices enroll with this machine.")

    mutating func run() async throws {
        try await execute { context in
            let reply = try await TailboxClient.local(paths: context.paths, http: context.http).invite()
            let port = (try? DaemonConfig.load(from: context.paths.configFile).listenPort) ?? Protocol.defaultPort
            print("Code: \(reply.code)   (valid for 10 minutes, works once)")
            print("On the other device run:  tailbox join <name> \(machineName())\(port == Protocol.defaultPort ? "" : ":\(port)") \(reply.code)")
        }
    }
}

struct Status: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show what this machine's daemon is serving and who may reach it.")

    mutating func run() async throws {
        try await execute { context in
            let status = try await TailboxClient.local(paths: context.paths, http: context.http).status()
            print("\(status.machine)  tailboxd \(status.version)  pid \(status.pid)")
            for root in status.roots {
                var line = "  \(root.id): \(root.state.rawValue), version \(root.head)"
                if root.skipped > 0 { line += ", \(root.skipped) names skipped" }
                if let scanned = root.scannedAt { line += ", scanned \(timestamp(scanned * 1_000_000))" }
                print(line)
                if let detail = root.detail { print("    \(detail)") }
            }
            if status.devices.isEmpty { print("  no devices enrolled") }
            for device in status.devices {
                let seen = device.lastSeen.map { timestamp($0 * 1_000_000_000) } ?? "never"
                print("  device \(device.name)  \(device.id.prefix(8))  last seen \(seen)")
            }
        }
    }
}

struct Confirm: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Accept that a root's directory was replaced, after a safety stop.")

    @Argument(help: "Root id, e.g. home.")
    var root: String

    mutating func run() async throws {
        let root = root
        try await execute { context in
            let info = try await TailboxClient.local(paths: context.paths, http: context.http).confirm(root: root)
            print("\(info.id): \(info.state.rawValue)")
        }
    }
}

struct Rescan: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Ask the daemon to rescan a root now.")

    @Argument(help: "Root id, e.g. home.")
    var root: String

    mutating func run() async throws {
        let root = root
        try await execute { context in
            let info = try await TailboxClient.local(paths: context.paths, http: context.http).rescan(root: root)
            print("\(info.id): \(info.state.rawValue)")
        }
    }
}

struct Revoke: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Cut off an enrolled device. Its id is in `tailbox status`.")

    @Argument(help: "The device id, or its first 8 characters.")
    var id: String

    mutating func run() async throws {
        let id = id
        try await execute { context in
            let client = try TailboxClient.local(paths: context.paths, http: context.http)
            let devices = try await client.status().devices.filter { $0.id.hasPrefix(id) }
            guard devices.count == 1, let device = devices.first else {
                throw ValidationError(devices.isEmpty ? "No enrolled device starts with \(id)." : "More than one device starts with \(id); give more characters.")
            }
            try await client.revoke(deviceID: device.id)
            print("Revoked \(device.name).")
        }
    }
}

struct Watch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Print changes on a peer as they happen.")

    @Argument(help: "peer or peer~root, e.g. mac")
    var target: String

    mutating func run() async throws {
        let target = target
        try await execute { context in
            let address = try remote(target + ":")
            let client = try context.client(for: address)
            var cookie: Int64 = 0
            var incarnation: String?
            var primed = false
            while true {
                do {
                    let page = try await client.changes(root: address.root, since: cookie, incarnation: incarnation)
                    incarnation = page.incarnation
                    if primed {
                        for change in page.changes { print("\(change.deleted ? "deleted " : "changed ")\(change.path)") }
                    }
                    cookie = page.changes.last?.seq ?? cookie
                    if !page.more {
                        if !primed { cookie = page.head }
                        primed = true
                        try await Task.sleep(for: .seconds(1))
                    }
                } catch let error as ClientError where ["incarnation_changed", "cookie_ahead", "cookie_expired"].contains(error.code ?? "") {
                    cookie = 0
                    incarnation = nil
                    primed = false
                }
            }
        }
    }
}

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check that a peer is reachable, answers, and agrees on the time.")

    @Argument(help: "A peer name. Default: every enrolled peer.")
    var peer: String?

    mutating func run() async throws {
        let name = peer
        try await execute { context in
            let book = try context.book()
            let peers = try name.map { [try book.peer(named: $0)] } ?? book.peers
            if peers.isEmpty { print("No peers enrolled.") }
            var failed = false
            for peer in peers {
                let client = TailboxClient(peer: peer, http: context.http)
                let started = Date()
                do {
                    let hello = try await client.hello()
                    let roots = try await client.roots()
                    let skew = Double(hello.serverTimeMs) / 1000 - Date().timeIntervalSince1970
                    print("\(peer.name): ok  \(hello.machine) (\(hello.os))  \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                    for root in roots { print("  \(root.id): \(root.state.rawValue)\(root.detail.map { " (\($0))" } ?? "")") }
                    if abs(skew) > 5 { print("  warning: this device's clock differs from \(peer.name)'s by \(Int(skew)) s") }
                } catch let error as ClientError {
                    failed = true
                    print("\(peer.name): \(error)")
                }
            }
            if failed { throw ExitCode.failure }
        }
    }
}
