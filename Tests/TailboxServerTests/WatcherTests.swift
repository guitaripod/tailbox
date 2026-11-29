import Foundation
import Testing
import TailboxCore

@testable import TailboxServer

@Suite struct WatcherTests {
    private func path(_ text: String) throws -> RelativePath {
        try RelativePath(validating: text)
    }

    @Test func eventsUnderIgnoredPlacesAreCovered() throws {
        let rules = IgnoreRules.standard.merging(IgnoreRules(rooted: ["Library", ".cache"]))
        for covered in ["Library", "Library/Caches/com.apple.Safari/x", "Dev/app/DerivedData/Build", "Dev/site/node_modules/react", ".cache/pip", "a/b/.DS_Store"] {
            #expect(rules.covers(try path(covered)), "\(covered)")
        }
        for open in ["", "Dev/app/Sources", "LibraryNotes", "Dev/Library", "Music/node_modulesish"] {
            #expect(!rules.covers(try path(open)), "\(open)")
        }
    }

    @Test func aBurstFoldsIntoTheSubtreesOfItsAncestors() throws {
        let collector = DirtyCollector(minimumInterval: 0, overflowThreshold: 3, coarseDepth: 2)
        for directory in ["Dev/a/x1", "Dev/a/x2/deep", "Dev/b", "Music/z/1"] {
            collector.mark(try path(directory))
        }
        #expect(collector.pendingCount.directories == 0)
        let released = collector.release()
        #expect(!released.overflow)
        #expect(released.directories.isEmpty)
        #expect(Set(released.subtrees) == Set([try path("Dev/a"), try path("Dev/b"), try path("Music/z")]))
    }

    @Test func aQuietDirectoryIsReleasedAsItself() throws {
        let collector = DirtyCollector(minimumInterval: 0)
        collector.mark(try path("Documents/notes"))
        let released = collector.release()
        #expect(released.directories == [try path("Documents/notes")])
        #expect(released.subtrees.isEmpty && !released.overflow)
    }
}
