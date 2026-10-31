import Foundation

public enum PathError: Error, Equatable, Sendable {
    case empty
    case absolute
    case emptyComponent
    case dotComponent
    case nulByte
    case componentTooLong
    case reserved
}

/// A path inside a root: components only, never absolute, never `.` or `..`.
///
/// Identity is the component's UTF-8 bytes. Swift's own `String` equality treats a precomposed and a
/// decomposed `é` as the same name, but ext4 and btrfs hold them as two files, so every comparison and
/// hash here goes through the bytes.
public struct RelativePath: Sendable, Hashable, Comparable, CustomStringConvertible {
    public static let maxComponentBytes = 255
    public static let partPrefix = ".tailbox-part-"
    public static let metaDirectory = ".tailbox"

    public let components: [String]

    public static let root = RelativePath(trusted: [])

    init(trusted components: [String]) {
        self.components = components
    }

    /// Parses the wire form: `a/b/c`, no leading or trailing slash, no empty, `.` or `..` component.
    /// The empty string is the root itself.
    public init(validating string: String, allowRoot: Bool = true) throws {
        if string.isEmpty {
            guard allowRoot else { throw PathError.empty }
            self.components = []
            return
        }
        if string.hasPrefix("/") { throw PathError.absolute }
        var parsed: [String] = []
        for part in string.split(separator: "/", omittingEmptySubsequences: false) {
            parsed.append(try Self.validated(String(part)))
        }
        if parsed.first.map({ Self.sameBytes($0, Self.metaDirectory) }) == true { throw PathError.reserved }
        self.components = parsed
    }

    static func validated(_ name: String) throws -> String {
        if name.isEmpty { throw PathError.emptyComponent }
        if name == "." || name == ".." { throw PathError.dotComponent }
        if name.utf8.contains(0) { throw PathError.nulByte }
        if name.utf8.count > maxComponentBytes { throw PathError.componentTooLong }
        if name.hasPrefix(partPrefix) { throw PathError.reserved }
        return name
    }

    public var string: String { components.joined(separator: "/") }
    public var description: String { string }
    public var isRoot: Bool { components.isEmpty }
    public var name: String? { components.last }

    public var parent: RelativePath? {
        guard !components.isEmpty else { return nil }
        return RelativePath(trusted: Array(components.dropLast()))
    }

    public func appending(_ name: String) throws -> RelativePath {
        var next = components
        next.append(try Self.validated(name))
        if next.count == 1, Self.sameBytes(next[0], Self.metaDirectory) { throw PathError.reserved }
        return RelativePath(trusted: next)
    }

    public func isDescendant(of other: RelativePath) -> Bool {
        guard components.count > other.components.count else { return false }
        return zip(components, other.components).allSatisfy { Self.sameBytes($0, $1) }
    }

    public static func == (lhs: RelativePath, rhs: RelativePath) -> Bool {
        lhs.components.count == rhs.components.count
            && zip(lhs.components, rhs.components).allSatisfy { sameBytes($0, $1) }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(components.count)
        for component in components {
            for byte in component.utf8 { hasher.combine(byte) }
            hasher.combine(UInt8(0))
        }
    }

    public static func < (lhs: RelativePath, rhs: RelativePath) -> Bool {
        for (left, right) in zip(lhs.components, rhs.components) where !sameBytes(left, right) {
            return left.utf8.lexicographicallyPrecedes(right.utf8)
        }
        return lhs.components.count < rhs.components.count
    }

    public static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }
}
