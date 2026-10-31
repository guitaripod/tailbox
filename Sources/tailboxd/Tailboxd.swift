import ArgumentParser
import Foundation
import Logging
import TailboxCore
import TailboxServer

@main
struct TailboxDaemon: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tailboxd",
        abstract: "Serves this machine's roots to the rest of the tailnet.",
        version: TailboxVersion.current,
        subcommands: [Run.self, Initialize.self],
        defaultSubcommand: Run.self
    )

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Run the daemon in the foreground.")

        @Option(help: "Log level: trace, debug, info, warning, error.")
        var logLevel: String = "info"

        mutating func run() async throws {
            let paths = TailboxPaths.resolve()
            try paths.createDirectories()
            LogSetup.bootstrap(
                file: paths.logFile, level: Logger.Level(rawValue: logLevel) ?? .info, console: isatty(STDERR_FILENO) != 0
            )
            let config: DaemonConfig
            do {
                config = try DaemonConfig.load(from: paths.configFile)
            } catch {
                throw ValidationError("Cannot read \(paths.configFile.path): \(error). Run `tailboxd init` to create it.")
            }
            try await Daemon(paths: paths, config: config).run()
        }
    }

    struct Initialize: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "init", abstract: "Write a starting config that serves your home directory. Never overwrites one."
        )

        @Option(name: .customLong("root"), help: "A root as id=/absolute/path. Repeatable. Default: home=$HOME.")
        var roots: [String] = []

        @Option(help: "Port to listen on.")
        var port: Int?

        mutating func run() throws {
            let paths = TailboxPaths.resolve()
            try paths.createDirectories()
            if FileManager.default.fileExists(atPath: paths.configFile.path) {
                print("Config already exists at \(paths.configFile.path); left as it is.")
                return
            }
            var config = Daemon.defaultConfig()
            if !roots.isEmpty {
                config.roots = try roots.map { spec in
                    guard let equals = spec.firstIndex(of: "=") else { throw ValidationError("--root takes id=/path, got \(spec)") }
                    return RootConfig(id: String(spec[..<equals]), path: String(spec[spec.index(after: equals)...]))
                }
            }
            if let port { config.port = port }
            try config.write(to: paths.configFile)
            _ = try DaemonConfig.load(from: paths.configFile)
            print("Wrote \(paths.configFile.path)")
        }
    }
}
