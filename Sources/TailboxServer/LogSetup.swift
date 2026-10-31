import Foundation
import Logging

/// A log file that cannot grow without bound: it rolls over at 5 MB and keeps three generations.
final class RotatingFile: @unchecked Sendable {
    private let url: URL
    private let limit: Int
    private let generations: Int
    private let lock = NSLock()
    private var handle: FileHandle?
    private var written = 0

    init(url: URL, limit: Int = 5 * 1024 * 1024, generations: Int = 3) {
        self.url = url
        self.limit = limit
        self.generations = generations
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        open()
    }

    private func open() {
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: url)
        written = Int((try? handle?.seekToEnd()) ?? 0)
    }

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if written + data.count > limit { rotate() }
        try? handle?.write(contentsOf: data)
        written += data.count
    }

    private func rotate() {
        try? handle?.close()
        let manager = FileManager.default
        try? manager.removeItem(at: url.appendingPathExtension("\(generations)"))
        for index in stride(from: generations - 1, through: 1, by: -1) {
            try? manager.moveItem(at: url.appendingPathExtension("\(index)"), to: url.appendingPathExtension("\(index + 1)"))
        }
        try? manager.moveItem(at: url, to: url.appendingPathExtension("1"))
        open()
    }
}

struct TailboxLogHandler: LogHandler {
    let label: String
    let file: RotatingFile?
    let console: Bool
    var logLevel: Logger.Level = .info
    var metadata: Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        var line = "\(stamp) [\(event.level)] \(label): \(event.message)"
        let merged = metadata.merging(event.metadata ?? [:]) { $1 }
        if !merged.isEmpty { line += " " + merged.map { "\($0)=\($1)" }.sorted().joined(separator: " ") }
        file?.append(line)
        if console { FileHandle.standardError.write(Data((line + "\n").utf8)) }
    }
}

public enum LogSetup {
    public static func bootstrap(file: URL?, level: Logger.Level, console: Bool) {
        let rotating = file.map { RotatingFile(url: $0) }
        LoggingSystem.bootstrap { label in
            var handler = TailboxLogHandler(label: label, file: rotating, console: console)
            handler.logLevel = level
            return handler
        }
    }
}
