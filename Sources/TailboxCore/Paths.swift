import Foundation

/// Where Tailbox keeps its files. `TAILBOX_HOME` moves all of it under one directory, which is how tests and
/// the headless harness run beside the real daemon without touching it.
public struct TailboxPaths: Sendable {
    public let config: URL
    public let state: URL
    public let logs: URL

    public init(config: URL, state: URL, logs: URL) {
        self.config = config
        self.state = state
        self.logs = logs
    }

    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> TailboxPaths {
        if let override = environment["TAILBOX_HOME"], !override.isEmpty {
            let base = URL(fileURLWithPath: override, isDirectory: true)
            return TailboxPaths(
                config: base.appendingPathComponent("config", isDirectory: true),
                state: base.appendingPathComponent("state", isDirectory: true),
                logs: base.appendingPathComponent("logs", isDirectory: true)
            )
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        #if canImport(Darwin)
        let support = home.appendingPathComponent("Library/Application Support/Tailbox", isDirectory: true)
        return TailboxPaths(
            config: support,
            state: support.appendingPathComponent("state", isDirectory: true),
            logs: home.appendingPathComponent("Library/Logs/Tailbox", isDirectory: true)
        )
        #else
        let configBase = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(".config", isDirectory: true)
        let stateBase = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(".local/state", isDirectory: true)
        return TailboxPaths(
            config: configBase.appendingPathComponent("tailbox", isDirectory: true),
            state: stateBase.appendingPathComponent("tailbox", isDirectory: true),
            logs: stateBase.appendingPathComponent("tailbox/logs", isDirectory: true)
        )
        #endif
    }

    public var configFile: URL { config.appendingPathComponent("config.json") }
    public var peersFile: URL { config.appendingPathComponent("peers.json") }
    public var adminTokenFile: URL { state.appendingPathComponent("admin.token") }
    public var securityDatabase: URL { state.appendingPathComponent("security.sqlite") }
    public var logFile: URL { logs.appendingPathComponent("tailboxd.log") }

    public func createDirectories() throws {
        for url in [config, state, logs] {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        }
    }
}

public struct RootConfig: Codable, Sendable, Equatable {
    public var id: String
    public var name: String?
    public var path: String
    public var ignore: [String]?

    public init(id: String, name: String? = nil, path: String, ignore: [String]? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.ignore = ignore
    }

    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 40 && id.utf8.allSatisfy {
            ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D || $0 == 0x5F
        }
    }
}

public struct DaemonConfig: Codable, Sendable, Equatable {
    public var machine: String?
    public var port: Int?
    public var roots: [RootConfig]
    public var hosts: [String]?

    public init(machine: String? = nil, port: Int? = nil, roots: [RootConfig], hosts: [String]? = nil) {
        self.machine = machine
        self.port = port
        self.roots = roots
        self.hosts = hosts
    }

    public static func load(from url: URL) throws -> DaemonConfig {
        let config = try JSONDecoder().decode(DaemonConfig.self, from: Data(contentsOf: url))
        var seen = Set<String>()
        for root in config.roots {
            guard RootConfig.isValidID(root.id) else {
                throw ConfigError.invalid("root id \"\(root.id)\" must be lowercase letters, digits, - or _")
            }
            guard seen.insert(root.id).inserted else { throw ConfigError.invalid("root id \"\(root.id)\" appears twice") }
            guard root.path.hasPrefix("/") else { throw ConfigError.invalid("root \"\(root.id)\" needs an absolute path") }
        }
        return config
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    public var listenPort: Int { port ?? Protocol.defaultPort }
}

public enum ConfigError: Error, CustomStringConvertible {
    case invalid(String)

    public var description: String {
        switch self {
        case .invalid(let message): message
        }
    }
}

public func machineName() -> String {
    var buffer = [CChar](repeating: 0, count: 256)
    gethostname(&buffer, buffer.count - 1)
    let full = String(cString: buffer)
    let short = full.split(separator: ".").first.map(String.init) ?? full
    return short.isEmpty ? "unknown" : short
}

public enum TailboxVersion {
    public static let current = "0.1.1"
}
