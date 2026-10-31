import Foundation

@testable import TailboxCore

struct Sandbox {
    let base: URL
    let root: URL
    let state: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("tailbox-\(UUID().uuidString)")
        root = base.appendingPathComponent("root")
        state = base.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    }

    func write(_ relative: String, _ text: String = "hello") throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: false, encoding: .utf8)
    }

    func read(_ relative: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    func exists(_ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path)
    }

    func engine(rules: IgnoreRules = IgnoreRules.standard) async -> RootEngine {
        let engine = RootEngine(settings: .init(id: "test", name: "test", path: root.path, rules: rules, stateDirectory: state))
        await engine.start()
        await engine.settle()
        return engine
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }
}

func path(_ string: String) -> RelativePath {
    try! RelativePath(validating: string)
}

func upload(
    _ engine: RootEngine, to target: String, text: String, id: String = UUID().uuidString.lowercased(), base: Int64 = 0,
    device: String = "mac"
) async throws -> UploadOutcome {
    let bytes = Array(text.utf8)
    guard case .session(let session) = try await engine.beginUpload(path: path(target), id: id, length: Int64(bytes.count), offset: 0) else {
        fatalError("unexpected completed upload")
    }
    try bytes.withUnsafeBytes { try session.append($0) }
    return try await engine.finishUpload(session, commit: CommitRequest(base: base, device: device))
}
