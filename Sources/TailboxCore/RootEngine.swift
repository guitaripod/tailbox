import Foundation
import Logging

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// One served root: the directory, its ledger, and everything that keeps the two honest.
///
/// The engine is an actor so that a scan step and a write commit never interleave: each is a run of blocking
/// calls with no suspension point inside, which is what lets a commit trust the ledger row it just refreshed.
public actor RootEngine {
    public struct Settings: Sendable {
        public var id: String
        public var name: String
        public var path: String
        public var rules: IgnoreRules
        public var stateDirectory: URL
        public var fullScanInterval: TimeInterval

        public init(
            id: String, name: String, path: String, rules: IgnoreRules, stateDirectory: URL,
            fullScanInterval: TimeInterval = 6 * 3600
        ) {
            self.id = id
            self.name = name
            self.path = path
            self.rules = rules
            self.stateDirectory = stateDirectory
            self.fullScanInterval = fullScanInterval
        }
    }

    struct Marker: Codable {
        var marker: String
        var root: String
        var created: Int64
    }

    static let markerPath = RelativePath(trusted: [RelativePath.metaDirectory, "root.json"])
    static let trashRetention: TimeInterval = 30 * 24 * 3600

    public let settings: Settings
    public private(set) var state: RootState = .starting
    public private(set) var detail: String?
    public private(set) var skipped = 0
    public private(set) var scannedAt: Date?
    private var scanStarted = Date()
    private var lastScanDuration: TimeInterval = 0

    var backend: Backend?
    var activeUploads = Set<String>()
    let log: Logger

    private var directoryObserver: (@Sendable (RelativePath) -> Void)?
    private var degraded = false
    private var queue: [(path: RelativePath, recursive: Bool)] = []
    private var queued = Set<RelativePath>()
    private var draining = false
    private var fullScanActive = false
    private var scanSkipped = 0
    private var maintenance: Task<Void, Never>?
    private var held = Set<RelativePath>()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var lastValidated = Date.distantPast

    /// What an operation needs from the root, bundled so it can cross onto a dispatch thread as one value.
    struct Backend: Sendable {
        let safe: SafeRoot
        let ledger: Ledger
        let reconciler: Reconciler

        func observe(_ path: RelativePath, _ facts: FileFacts) -> Observed {
            Observed(
                path: path, kind: facts.kind, size: facts.size, mtimeNs: facts.mtimeNs, mode: facts.mode,
                inode: facts.inode, symlinkTarget: facts.symlinkTarget,
                mountpoint: facts.kind == .directory && facts.device != safe.device
            )
        }
    }

    private enum Opened: Sendable {
        case ready(Backend)
        case needsConfirmation(Backend, String)
        case unavailable(String)
    }

    public init(settings: Settings) {
        self.settings = settings
        self.log = Logger(label: "tailbox.root.\(settings.id)")
    }

    public func start() async {
        await open()
        maintenance = Task { [weak self] in await self?.maintain() }
    }

    /// Told of every directory the ledger learns about, so a watcher can cover it.
    public func setDirectoryObserver(_ observer: @escaping @Sendable (RelativePath) -> Void) {
        directoryObserver = observer
    }

    /// A watcher that could not cover the whole tree asks for the safety-net scan to run more often.
    public func setDegraded(_ value: Bool) {
        degraded = value
    }

    public func stop() {
        maintenance?.cancel()
        maintenance = nil
        queue.removeAll()
        queued.removeAll()
    }

    public func info() -> RootInfo {
        let head = (try? backend?.ledger.head()) ?? 0
        let incarnation = (try? backend?.ledger.incarnation()) ?? ""
        return RootInfo(
            id: settings.id, name: settings.name, incarnation: incarnation, head: head, state: state,
            detail: detail, skipped: skipped, scannedAt: scannedAt.map { Int64($0.timeIntervalSince1970 * 1000) }
        )
    }

    func markUnavailable(_ reason: String) {
        if state != .unavailable { log.warning("root unavailable: \(reason)") }
        state = .unavailable
        detail = reason
        queue.removeAll()
        queued.removeAll()
        fullScanActive = false
    }

    // MARK: Opening

    /// Opens the root off the actor: every call in here may block, and none may hold up a request.
    private func open() async {
        let settings = self.settings
        let outcome: Opened
        do {
            outcome = try await offload { try Self.prepare(settings) }
        } catch {
            markUnavailable(String(describing: error))
            return
        }
        switch outcome {
        case .unavailable(let reason):
            markUnavailable(reason)
        case .needsConfirmation(let opened, let reason):
            backend = opened
            state = .needsConfirmation
            detail = reason
            log.warning("\(reason)")
        case .ready(let opened):
            backend = opened
            detail = nil
            lastValidated = Date()
            if state != .ready { state = .scanning }
            requestFullScan()
        }
    }

    private static func prepare(_ settings: Settings) throws -> Opened {
        let safe = try SafeRoot(path: settings.path)
        let ledger = try Ledger(url: settings.stateDirectory.appendingPathComponent("\(settings.id).sqlite"))
        let backend = Backend(safe: safe, ledger: ledger, reconciler: Reconciler(safe: safe, ledger: ledger, rules: settings.rules))
        let facts = try safe.rootFacts()
        var markerID = readMarker(safe)
        if markerID == nil {
            let stored = try ledger.meta("marker")
            if stored != nil, try ledger.liveCount() > 0 {
                guard !(try rootLooksEmpty(backend)) else {
                    return .unavailable("the root has lost its marker and is empty; is its volume mounted?")
                }
                markerID = stored
            } else {
                markerID = UUID().uuidString.lowercased()
            }
            try writeMarker(safe, markerID!, rootID: settings.id)
        }
        try ledger.adopt(markerID: markerID!, rootID: settings.id)
        if let known = try ledger.meta("root_inode"), known != String(facts.inode) {
            return .needsConfirmation(backend, "the root directory is a different directory than last time (inode changed)")
        }
        try ledger.setMeta("root_inode", String(facts.inode))
        pruneBeforeServing(ledger, rootID: settings.id)
        return .ready(backend)
    }

    /// Prunes old tombstones before the root serves. The ledger is a cache, so a prune that fails (a nearly full
    /// disk refusing the vacuum) is logged and left to the hourly prune, never a reason to keep the root offline.
    private static func pruneBeforeServing(_ ledger: Ledger, rootID: String) {
        do {
            _ = try ledger.pruneTombstones()
        } catch {
            Logger(label: "tailbox.root.\(rootID)").warning(
                "could not prune old tombstones at startup: \(error); serving anyway, the hourly prune tries again"
            )
        }
    }

    private static func readMarker(_ safe: SafeRoot) -> String? {
        guard let data = try? safe.readSmallFile(markerPath) else { return nil }
        return try? JSONDecoder().decode(Marker.self, from: data).marker
    }

    private static func writeMarker(_ safe: SafeRoot, _ markerID: String, rootID: String) throws {
        let marker = Marker(marker: markerID, root: rootID, created: Int64(Date().timeIntervalSince1970 * 1000))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let directory = try safe.metaDirectory()
        defer { close(directory) }
        try safe.writeFile(try encoder.encode(marker), in: directory, name: "root.json", display: ".tailbox/root.json")
    }

    private static func rootLooksEmpty(_ backend: Backend) throws -> Bool {
        let (listing, _) = try backend.safe.list(.root)
        let names = Set(listing.items.map(\.name))
        return !listing.items.contains { !backend.reconciler.rules.ignores(name: $0.name, in: .root, siblings: names) }
    }

    // MARK: Validity and serialisation

    /// The marker is the root's proof of identity. Checked at most once a second, and always before a scan
    /// applies anything, it is what turns an unmounted volume into "unavailable" rather than into a delete of
    /// every file.
    func ensureValid(_ backend: Backend, force: Bool = false) async -> Bool {
        if !force, Date().timeIntervalSince(lastValidated) < 1 { return true }
        let marker = try? await offload { try backend.safe.facts(Self.markerPath) }
        if let marker, marker.kind == .file {
            lastValidated = Date()
            return true
        }
        markUnavailable("the root's marker is gone; is its volume mounted?")
        return false
    }

    func requireUsable() async throws -> Backend {
        switch state {
        case .unavailable:
            throw EngineError.unavailable(detail ?? "the root is unavailable")
        case .needsConfirmation:
            throw EngineError.needsConfirmation(detail ?? "the root needs confirmation")
        case .starting, .scanning, .ready:
            guard let backend else { throw EngineError.unavailable("the root is starting") }
            guard await ensureValid(backend) else { throw EngineError.unavailable(detail ?? "the root is unavailable") }
            return backend
        }
    }

    /// Takes the named directories, waiting while any is held. Scan steps and writes both take the directory
    /// they change, so a step's stale listing can never overwrite what a commit just recorded; directories
    /// are always taken in byte order so two writers cannot wait on each other.
    func lock(_ directories: [RelativePath]) async {
        for directory in Set(directories).sorted() {
            while held.contains(directory) {
                await withCheckedContinuation { waiting.append($0) }
            }
            held.insert(directory)
        }
    }

    func unlock(_ directories: [RelativePath]) {
        for directory in directories { held.remove(directory) }
        let ready = waiting
        waiting.removeAll()
        for continuation in ready { continuation.resume() }
    }

    public func confirmRoot() async {
        guard let backend, state == .needsConfirmation, let facts = try? backend.safe.rootFacts() else { return }
        try? backend.ledger.setMeta("root_inode", String(facts.inode))
        detail = nil
        state = .scanning
        lastValidated = Date()
        requestFullScan()
    }

    private func maintain() async {
        var lastPrune = Date.distantPast
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(30))
            if Task.isCancelled { break }
            switch state {
            case .unavailable:
                await open()
            case .ready:
                let base = degraded ? min(settings.fullScanInterval, 120) : settings.fullScanInterval
                let interval = max(base, lastScanDuration * (degraded ? 3 : 10))
                if Date().timeIntervalSince(scannedAt ?? .distantPast) > interval { requestFullScan() }
            case .starting, .scanning, .needsConfirmation:
                break
            }
            if state == .ready, Date().timeIntervalSince(lastPrune) > 3600 {
                lastPrune = Date()
                await prune()
            }
        }
    }

    private func prune() async {
        guard let backend else { return }
        do {
            let count = try await offload(qos: .utility) { try backend.ledger.pruneTombstones() }
            if count > 0 { log.info("pruned \(count) old tombstones") }
        } catch {
            log.warning("could not prune old tombstones: \(error); trying again in an hour")
        }
        let cutoff = Date().addingTimeInterval(-Self.trashRetention)
        let purged = (try? await offload { Self.purgeTrash(backend.safe, before: cutoff) }) ?? []
        for name in purged { log.info("purged trash \(name)") }
    }

    private static func purgeTrash(_ safe: SafeRoot, before cutoff: Date) -> [String] {
        guard let trash = try? safe.openDirectory(RelativePath(trusted: [RelativePath.metaDirectory, "trash"])),
              let (listing, _) = try? SafeRoot.list(directoryFD: dup(trash), display: ".tailbox/trash") else { return [] }
        defer { close(trash) }
        var purged: [String] = []
        for item in listing.items where item.facts.kind == .directory {
            guard let stamp = parseStamp(item.name), stamp < cutoff else { continue }
            if (try? safe.removeTree(in: trash, name: item.name, display: ".tailbox/trash/" + item.name)) != nil {
                purged.append(item.name)
            }
        }
        return purged
    }

    static func stampFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }

    static func parseStamp(_ name: String) -> Date? {
        stampFormatter().date(from: String(name.prefix(15)))
    }

    public func requestFullScan() {
        guard !fullScanActive, backend != nil, state != .unavailable, state != .needsConfirmation else { return }
        fullScanActive = true
        scanSkipped = 0
        scanStarted = Date()
        queue.append((.root, true))
        kick()
    }

    public func markDirty(_ directory: RelativePath, recursive: Bool = false) {
        guard state == .ready || state == .scanning else { return }
        if recursive {
            guard !queue.contains(where: { $0.path == directory && $0.recursive }) else { return }
            queue.append((directory, true))
        } else if queued.insert(directory).inserted {
            queue.append((directory, false))
        }
        kick()
    }

    public func noteOverflow() {
        requestFullScan()
    }

    func enqueueDiscovered(_ result: StepResult) {
        for entry in result.changed where entry.kind == .directory && entry.alive && !entry.mountpoint {
            guard let path = try? RelativePath(validating: entry.path) else { continue }
            queue.append((path, true))
            directoryObserver?(path)
        }
        if !queue.isEmpty { kick() }
    }

    private func kick() {
        guard !draining else { return }
        Task { await self.drain() }
    }

    /// Works through the queue one directory at a time. Each step runs on a dispatch thread while the actor
    /// is free, so a request never waits behind a scan, however long a directory takes to read.
    private func drain() async {
        guard !draining else { return }
        draining = true
        defer { draining = false }
        while let work = queue.popLast() {
            if !work.recursive { queued.remove(work.path) }
            guard let backend, await ensureValid(backend, force: work.path.isRoot) else {
                queue.removeAll()
                queued.removeAll()
                return
            }
            if !work.path.isRoot, (try? backend.ledger.entry(at: work.path))?.alive != true { continue }
            let started = Date()
            do {
                let result = try await step(work.path, qos: .utility)
                scanSkipped += result.skippedNames + result.unreadable
                if work.recursive {
                    for child in result.subdirectories { queue.append((child, true)) }
                    for entry in result.changed where entry.kind == .directory && entry.alive && !entry.mountpoint {
                        if let path = try? RelativePath(validating: entry.path) { directoryObserver?(path) }
                    }
                } else {
                    enqueueDiscovered(result)
                }
            } catch EngineError.unavailable(let reason) {
                markUnavailable(reason)
                return
            } catch let error as EngineError {
                scanSkipped += 1
                log.debug("skipped \(work.path.string.isEmpty ? "/" : work.path.string): \(error)")
            } catch {
                log.error("scan step failed: \(error)")
            }
            await easeOff(after: started, background: work.recursive)
        }
        if fullScanActive {
            fullScanActive = false
            skipped = scanSkipped
            scannedAt = Date()
            lastScanDuration = Date().timeIntervalSince(scanStarted)
            if state == .scanning { state = .ready }
            try? backend?.ledger.setMeta("scanned_at", String(Int64(Date().timeIntervalSince1970)))
            log.info("scan complete in \(Int(lastScanDuration)) s: \((try? backend?.ledger.liveCount()) ?? 0) entries, \(skipped) skipped")
        }
    }

    /// A background scan gives back as much time as it takes, up to 200 ms per directory, so reading a
    /// few million files never starves the machine's other work (the network included). A directory that a
    /// watcher flagged is never delayed, and neither is a scan with live changes waiting.
    private func easeOff(after started: Date, background: Bool) async {
        guard background, queued.isEmpty else { return }
        let spent = Date().timeIntervalSince(started)
        let pause = min(spent * Self.scanPauseRatio, 0.2)
        if pause > 0.001 { try? await Task.sleep(for: .seconds(pause)) }
    }

    static let scanPauseRatio = 1.0

    /// Waits until nothing is queued. Tests and `--wait` callers use this; the server itself never blocks on it.
    public func settle() async {
        while draining || !queue.isEmpty || fullScanActive {
            kick()
            try? await Task.sleep(for: .milliseconds(20))
            if state == .unavailable || state == .needsConfirmation { return }
        }
    }

    // MARK: Reads

    public func changes(since: Int64, limit: Int) async throws -> ChangePage {
        let backend = try await requireUsable()
        do {
            var page = try backend.ledger.changes(since: since, limit: min(max(limit, 1), 5000))
            page.complete = state == .ready
            return page
        } catch LedgerError.cookieAhead(let head) {
            throw EngineError.cookieAhead(head: head)
        } catch LedgerError.cookieExpired(let floor) {
            throw EngineError.cookieExpired(floor: floor)
        }
    }

    /// Rescans one directory under its lock and returns what changed.
    func step(_ directory: RelativePath, qos: DispatchQoS.QoSClass = .userInitiated) async throws -> StepResult {
        guard let backend else { throw EngineError.unavailable("the root is starting") }
        await lock([directory])
        defer { unlock([directory]) }
        do {
            return try await offload(qos: qos) { try backend.reconciler.step(directory) }
        } catch let error as FSError {
            throw EngineError.from(error)
        }
    }

    @discardableResult
    func refresh(directory: RelativePath) async throws -> StepResult {
        let result = try await step(directory)
        enqueueDiscovered(result)
        return result
    }

    /// Makes sure a directory is known to the ledger, scanning its ancestors on the way down. A name the
    /// ignore rules hide never becomes known, so it stays unreachable by any route.
    func ensureVisible(_ path: RelativePath, _ backend: Backend) async throws {
        if path.isRoot { return }
        if let entry = try backend.ledger.entry(at: path), entry.alive { return }
        guard let parent = path.parent else { return }
        try await ensureVisible(parent, backend)
        try await refresh(directory: parent)
        guard let entry = try backend.ledger.entry(at: path), entry.alive else { throw EngineError.notFound }
    }

    func rootEntry(_ backend: Backend) throws -> Entry {
        let facts = try backend.safe.rootFacts()
        return Entry(
            path: "", kind: .directory, size: 0, mtimeNs: facts.mtimeNs, mode: facts.mode,
            seq: try backend.ledger.head()
        )
    }

    /// The ledger row for `path` after checking it against the file system right now. A path that is
    /// hidden, unreadable or gone is `notFound`.
    func fresh(_ path: RelativePath, _ backend: Backend) async throws -> Entry {
        if path.isRoot { return try rootEntry(backend) }
        guard let parent = path.parent else { throw EngineError.notFound }
        try await ensureVisible(parent, backend)
        let known = try backend.ledger.entry(at: path)
        let facts: FileFacts?
        do {
            facts = try await offload { try backend.safe.facts(path) }
        } catch let error as FSError {
            throw EngineError.from(error)
        }
        guard let facts else {
            if let known, known.alive { try backend.ledger.apply([.gone(path)]) }
            throw EngineError.notFound
        }
        if let known, known.alive, !backend.observe(path, facts).differs(from: known) { return known }
        try await refresh(directory: parent)
        guard let entry = try backend.ledger.entry(at: path), entry.alive else { throw EngineError.notFound }
        return entry
    }

    public func list(_ directory: RelativePath) async throws -> [Entry] {
        let backend = try await requireUsable()
        let entry = try await fresh(directory, backend)
        guard entry.kind == .directory else { throw EngineError.notADirectory }
        if entry.mountpoint { return [] }
        try await refresh(directory: directory)
        return try backend.ledger.children(of: directory)
    }

    public func stat(_ path: RelativePath) async throws -> Entry {
        let backend = try await requireUsable()
        return try await fresh(path, backend)
    }

    public final class ReadHandle: @unchecked Sendable {
        public let descriptor: Int32
        public let entry: Entry
        public let size: Int64

        init(descriptor: Int32, entry: Entry, size: Int64) {
            self.descriptor = descriptor
            self.entry = entry
            self.size = size
        }

        deinit {
            close(descriptor)
        }
    }

    /// Opens a file for streaming. The entry returned describes the very file the descriptor holds, even if
    /// it changed an instant before, so its `seq` is a sound `ETag` for the bytes about to be read.
    public func openForRead(_ path: RelativePath) async throws -> ReadHandle {
        let backend = try await requireUsable()
        let known = try await fresh(path, backend)
        guard known.kind != .directory else { throw EngineError.isDirectory }
        guard known.kind == .file else { throw EngineError.notAFile }
        let opened: (descriptor: Int32, facts: FileFacts)
        do {
            opened = try await offload {
                let (descriptor, facts) = try backend.safe.openFile(path)
                return (descriptor, facts)
            }
        } catch let error as FSError {
            throw EngineError.from(error)
        }
        try backend.ledger.apply([.seen(backend.observe(path, opened.facts))])
        guard let entry = try backend.ledger.entry(at: path), entry.alive else {
            close(opened.descriptor)
            throw EngineError.notFound
        }
        return ReadHandle(descriptor: opened.descriptor, entry: entry, size: opened.facts.size)
    }

    public func recordHash(_ hex: String, for entry: Entry) {
        guard let path = try? RelativePath(validating: entry.path) else { return }
        try? backend?.ledger.recordHash(hex, for: path, size: entry.size, mtimeNs: entry.mtimeNs)
    }

    public func allDirectories() -> [RelativePath] {
        ((try? backend?.ledger.directories()) ?? []).compactMap { try? RelativePath(validating: $0) }
    }
}
