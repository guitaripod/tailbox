import Foundation
import Hummingbird
import Logging
import NIOCore
import TailboxCore

public final class Daemon: Sendable {
    public let paths: TailboxPaths
    public let config: DaemonConfig
    private let logger = Logger(label: "tailbox.daemon")

    public init(paths: TailboxPaths, config: DaemonConfig) {
        self.paths = paths
        self.config = config
    }

    public static func defaultConfig() -> DaemonConfig {
        let machine = machineName()
        return DaemonConfig(
            machine: machine, port: Protocol.defaultPort,
            roots: [RootConfig(id: "home", name: "\(machine) home", path: FileManager.default.homeDirectoryForCurrentUser.path)]
        )
    }

    static func rules(for root: RootConfig) -> IgnoreRules {
        IgnoreRules.standard
            .merging(IgnoreRules.platformDefaults)
            .merging(IgnoreRules(rules: root.ignore ?? []))
    }

    /// Runs until the process is told to stop. A listener that cannot bind (the port is taken, the network is
    /// not up yet) is retried; the roots keep scanning and watching regardless.
    public func run() async throws {
        try paths.createDirectories()
        let security = try SecurityStore(url: paths.securityDatabase)
        _ = try security.ensureAdminToken(at: paths.adminTokenFile)
        let machine = config.machine ?? machineName()

        var engines: [(String, RootEngine)] = []
        var watchers: [RootWatcher] = []
        for root in config.roots {
            let engine = RootEngine(settings: .init(
                id: root.id, name: root.name ?? root.id, path: root.path, rules: Self.rules(for: root), stateDirectory: paths.state
            ))
            engines.append((root.id, engine))
            await engine.start()
            let watchedPath = (try? SafeRoot(path: root.path))?.path ?? root.path
            let watcher = makeWatcher(
                engine: engine, rootPath: watchedPath, rules: Self.rules(for: root), logger: Logger(label: "tailbox.watch.\(root.id)")
            )
            await watcher.start()
            watchers.append(watcher)
        }
        let policy = HostPolicy(machineNames: [machine.lowercased(), machineName().lowercased()], extraHosts: config.hosts ?? [])
        let state = ServerState(machine: machine, engines: engines, security: security, policy: policy)
        logger.info("tailboxd \(TailboxRoutes.version) serving \(config.roots.map(\.id).joined(separator: ", ")) on port \(config.listenPort)")

        defer {
            for watcher in watchers { watcher.stop() }
        }
        while !Task.isCancelled {
            do {
                let router = TailboxRoutes(state: state, logger: Logger(label: "tailbox.http")).build()
                let application = Application(
                    router: router,
                    server: .http1(configuration: .init(additionalChannelHandlers: [PeerGateHandler()], idleTimeout: .seconds(300))),
                    configuration: .init(address: .hostname("0.0.0.0", port: config.listenPort), serverName: "tailboxd"),
                    logger: Logger(label: "tailbox.server")
                )
                try await application.runService()
                break
            } catch is CancellationError {
                break
            } catch {
                logger.error("listener failed: \(error); retrying in 5 seconds")
                try? await Task.sleep(for: .seconds(5))
            }
        }
        for (_, engine) in engines { await engine.stop() }
    }
}
