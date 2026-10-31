import Foundation
import Testing

@testable import TailboxCore

@Suite struct PathTests {
    @Test func rejectsEscapesAndReservedNames() {
        for bad in ["/etc", "a//b", "a/", "../x", "a/../b", "a/./b", ".tailbox/root.json", "a/.tailbox-part-1", "a\u{0}b"] {
            #expect(throws: PathError.self) { try RelativePath(validating: bad) }
        }
        #expect((try? RelativePath(validating: "")) == .root)
        #expect(throws: PathError.self) { try RelativePath(validating: String(repeating: "a", count: 256)) }
    }

    @Test func keepsPrecomposedAndDecomposedNamesApart() throws {
        let composed = try RelativePath(validating: "caf\u{e9}")
        let decomposed = try RelativePath(validating: "cafe\u{301}")
        #expect(composed != decomposed)
        #expect(Set([composed, decomposed]).count == 2)
        #expect(composed.isDescendant(of: .root))
    }

    @Test func descendantsAndParents() throws {
        let a = try RelativePath(validating: "a/b")
        let c = try RelativePath(validating: "a/b/c")
        #expect(c.isDescendant(of: a))
        #expect(!a.isDescendant(of: c))
        #expect(!a.isDescendant(of: a))
        #expect(c.parent == a)
        #expect(RelativePath.root.parent == nil)
    }
}
