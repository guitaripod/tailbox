import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Names a root neither scans nor serves. A rule is an exact name or glob matched anywhere
/// (`node_modules`, `*.pyc`), a rooted path (`/Library`), or `name@sibling` which applies only
/// where the sibling exists (`target@Cargo.toml` hides a Rust build directory and nothing else
/// called `target`). The sibling may be a glob (`build@*.xcodeproj`).
public struct IgnoreRules: Sendable, Equatable {
    public var names: [String]
    public var rooted: [String]
    public var conditional: [(name: String, sibling: String)]

    public static func == (lhs: IgnoreRules, rhs: IgnoreRules) -> Bool {
        lhs.names == rhs.names && lhs.rooted == rhs.rooted
            && lhs.conditional.count == rhs.conditional.count
            && zip(lhs.conditional, rhs.conditional).allSatisfy { $0.name == $1.name && $0.sibling == $1.sibling }
    }

    public init(names: [String] = [], rooted: [String] = [], conditional: [(name: String, sibling: String)] = []) {
        self.names = names
        self.rooted = rooted
        self.conditional = conditional
    }

    public init(rules: [String]) {
        var names: [String] = []
        var rooted: [String] = []
        var conditional: [(name: String, sibling: String)] = []
        for rule in rules where !rule.isEmpty {
            if rule.hasPrefix("/") {
                rooted.append(String(rule.dropFirst()))
            } else if let at = rule.firstIndex(of: "@") {
                conditional.append((String(rule[..<at]), String(rule[rule.index(after: at)...])))
            } else {
                names.append(rule)
            }
        }
        self.init(names: names, rooted: rooted, conditional: conditional)
    }

    public static let standard = IgnoreRules(
        names: [
            ".DS_Store", "._*", "node_modules", "__pycache__", "DerivedData", ".Spotlight-V100", ".fseventsd",
            ".Trashes", ".venv", ".tox", "*.xcresult",
        ],
        rooted: [
            ".rustup", ".cargo/registry", ".cargo/git", ".bun", ".npm", ".nvm", ".pyenv", ".gradle", ".m2", "go/pkg",
        ],
        conditional: [
            ("target", "Cargo.toml"), (".build", "Package.swift"), ("build", "CMakeLists.txt"),
            (".gradle", "build.gradle"), (".gradle", "build.gradle.kts"), ("build", "*.xcodeproj"),
            ("build", "project.yml"),
        ]
    )

    public static var platformDefaults: IgnoreRules {
        #if canImport(Darwin)
        IgnoreRules(rooted: ["Library", ".Trash", ".cache"])
        #else
        IgnoreRules(rooted: [
            ".cache", ".local/share/Trash", ".local/share/baloo", ".local/share/Steam", ".local/share/flatpak",
            ".steam", ".var", ".wine", ".config/vivaldi", ".config/google-chrome", ".config/chromium",
            ".config/discord", ".config/BraveSoftware",
        ])
        #endif
    }

    public func merging(_ other: IgnoreRules) -> IgnoreRules {
        IgnoreRules(
            names: names + other.names,
            rooted: rooted + other.rooted,
            conditional: conditional + other.conditional
        )
    }

    public func ignores(name: String, in parent: RelativePath, siblings: @autoclosure () -> Set<String>) -> Bool {
        if name.hasPrefix(RelativePath.partPrefix) { return true }
        if parent.isRoot, RelativePath.sameBytes(name, RelativePath.metaDirectory) { return true }
        let path = parent.isRoot ? name : parent.string + "/" + name
        if rooted.contains(where: { RelativePath.sameBytes($0, path) }) { return true }
        for pattern in names where Self.matches(pattern: pattern, name: name) { return true }
        for rule in conditional where RelativePath.sameBytes(rule.name, name) {
            if siblings().contains(where: { Self.matches(pattern: rule.sibling, name: $0) }) { return true }
        }
        return false
    }

    /// Whether a change at `path` lies inside something these rules hide: under a rooted rule, under any part whose
    /// name a plain rule matches, or in an upload part. A watcher drops such events before they cost a rescan, which
    /// matters on macOS, where one FSEvents stream reports every write under the root (builds, caches, simulators).
    /// Conditional rules need the directory's listing, so they are left to the scan.
    public func covers(_ path: RelativePath) -> Bool {
        var prefix = ""
        for part in path.string.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            prefix = prefix.isEmpty ? part : prefix + "/" + part
            if part.hasPrefix(RelativePath.partPrefix) { return true }
            if rooted.contains(where: { RelativePath.sameBytes($0, prefix) }) { return true }
            if names.contains(where: { Self.matches(pattern: $0, name: part) }) { return true }
        }
        return false
    }

    static func matches(pattern: String, name: String) -> Bool {
        guard pattern.contains(where: { $0 == "*" || $0 == "?" || $0 == "[" }) else {
            return RelativePath.sameBytes(pattern, name)
        }
        return fnmatch(pattern, name, 0) == 0
    }
}
