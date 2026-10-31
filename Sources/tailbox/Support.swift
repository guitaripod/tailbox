import AsyncHTTPClient
import ArgumentParser
import Foundation
import TailboxClient
import TailboxCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

struct CLIContext {
    let paths = TailboxPaths.resolve()
    let http = TailboxClient.makeHTTPClient()

    func book() throws -> PeerBook {
        try PeerBook.load(from: paths.peersFile)
    }

    func client(for address: RemoteAddress) throws -> TailboxClient {
        TailboxClient(peer: try book().peer(named: address.peer), http: http)
    }

    func shutdown() async {
        try? await http.shutdown()
    }
}

/// Runs a command body, then closes the HTTP client and turns a failure into one clean line and exit status 1.
func execute(_ body: (CLIContext) async throws -> Void) async throws {
    let context = CLIContext()
    do {
        try await body(context)
    } catch let error as ClientError {
        await context.shutdown()
        FileHandle.standardError.write(Data("tailbox: \(error)\n".utf8))
        throw ExitCode.failure
    } catch {
        await context.shutdown()
        throw error
    }
    await context.shutdown()
}

func remote(_ text: String) throws -> RemoteAddress {
    guard let address = RemoteAddress.parse(text) else {
        throw ValidationError("\"\(text)\" is not a remote path. Write it as peer:path, for example mac:Dev/notes.md (or peer~root:path for another root).")
    }
    return address
}

func report(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

func humanSize(_ bytes: Int64) -> String {
    let units = ["B", "KiB", "MiB", "GiB", "TiB"]
    var value = Double(bytes)
    var index = 0
    while value >= 1024, index < units.count - 1 {
        value /= 1024
        index += 1
    }
    return index == 0 ? "\(bytes) B" : String(format: "%.1f %@", value, units[index])
}

func timestamp(_ nanoseconds: Int64) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: Date(timeIntervalSince1970: Double(nanoseconds) / 1_000_000_000))
}

func permissions(_ entry: Entry) -> String {
    let kind = entry.kind == .directory ? "d" : (entry.kind == .symlink ? "l" : "-")
    let bits = ["r", "w", "x"]
    var text = kind
    for shift in stride(from: 6, through: 0, by: -3) {
        for (index, symbol) in bits.enumerated() { text += (entry.mode >> UInt32(shift + 2 - index)) & 1 == 1 ? symbol : "-" }
    }
    return text
}

/// A progress line on stderr, only when someone is watching it and the transfer is big enough to notice.
final class ProgressLine: @unchecked Sendable {
    private let label: String
    private let lock = NSLock()
    private var last = Date.distantPast
    private let enabled: Bool

    init(label: String, size: Int64) {
        self.label = label
        enabled = isatty(STDERR_FILENO) != 0 && size > 4 * 1024 * 1024
    }

    func update(_ progress: TransferProgress) {
        guard enabled else { return }
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(last) > 0.2 || progress.done == progress.total else { return }
        last = now
        let percent = progress.total == 0 ? 100 : Int(progress.done * 100 / progress.total)
        FileHandle.standardError.write(Data("\r\(label): \(percent)% (\(humanSize(progress.done)) of \(humanSize(progress.total)))\u{1B}[K".utf8))
        if progress.done == progress.total { FileHandle.standardError.write(Data("\n".utf8)) }
    }
}
