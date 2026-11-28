import Foundation
import Testing
@testable import DiskKit

@Suite("IncrementalScan", .serialized)
struct IncrementalScanTests {

    private func makeTree() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dscope-inc-\(UUID().uuidString)")
        for directory in ["a/deep", "b", "c"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(directory), withIntermediateDirectories: true
            )
        }
        try Data(repeating: 1, count: 40_000).write(to: root.appendingPathComponent("a/one.bin"))
        try Data(repeating: 2, count: 20_000).write(to: root.appendingPathComponent("a/deep/two.bin"))
        try Data(repeating: 3, count: 10_000).write(to: root.appendingPathComponent("b/three.bin"))
        return root
    }

    private func scan(_ root: URL) -> Snapshot {
        let position = ChangeJournal.currentPosition()
        let scanner = DiskScanner()
        return Snapshot(
            root: scanner.scan(path: root.path),
            rootPath: root.path,
            volume: VolumeInfo(path: root.path),
            journalPosition: position
        )
    }

    /// The property that matters: an updated snapshot must equal a fresh one.
    private func expectMatchesFullScan(_ updated: Snapshot, _ root: URL, _ label: String) {
        let fresh = DiskScanner().scan(path: root.path)

        #expect(updated.totalSize == fresh.size, "\(label): size")
        #expect(updated.fileCount == fresh.fileCount, "\(label): file count")

        var freshNodes: [String: Int64] = [:]
        fresh.walk { freshNodes[$0.path] = $0.size }
        var updatedNodes: [String: Int64] = [:]
        updated.root.walk { updatedNodes[$0.path] = $0.size }

        #expect(updatedNodes.count == freshNodes.count, "\(label): node count")
        for (path, size) in freshNodes {
            #expect(updatedNodes[path] == size, "\(label): size of \(path)")
        }
    }

    @Test("a file added deep in the tree is picked up, and totals match a full scan")
    func detectsAddedFile() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }

        Thread.sleep(forTimeInterval: 0.6)
        let snapshot = scan(root)
        let originalSize = snapshot.totalSize
        Thread.sleep(forTimeInterval: 0.6)

        // Three levels down, where the root's own mtime does not move.
        try Data(repeating: 9, count: 100_000)
            .write(to: root.appendingPathComponent("a/deep/added.bin"))
        Thread.sleep(forTimeInterval: 0.8)

        let result = try IncrementalScan.update(snapshot)

        #expect(result.fellBackToFullScan == nil)
        #expect(result.snapshot.totalSize > originalSize)
        expectMatchesFullScan(result.snapshot, root, "added file")
    }

    @Test("a deleted subtree is removed, and totals match a full scan")
    func detectsDeletion() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }

        Thread.sleep(forTimeInterval: 0.6)
        let snapshot = scan(root)
        Thread.sleep(forTimeInterval: 0.6)

        try FileManager.default.removeItem(at: root.appendingPathComponent("a/deep"))
        Thread.sleep(forTimeInterval: 0.8)

        let result = try IncrementalScan.update(snapshot)

        #expect(result.fellBackToFullScan == nil)
        #expect(result.snapshot.root.node(atPath: root.appendingPathComponent("a/deep").path) == nil)
        expectMatchesFullScan(result.snapshot, root, "deletion")
    }

    @Test("a newly created directory appears, and totals match a full scan")
    func detectsNewDirectory() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }

        Thread.sleep(forTimeInterval: 0.6)
        let snapshot = scan(root)
        Thread.sleep(forTimeInterval: 0.6)

        let fresh = root.appendingPathComponent("c/brand-new")
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: false)
        try Data(repeating: 4, count: 60_000).write(to: fresh.appendingPathComponent("payload.bin"))
        Thread.sleep(forTimeInterval: 0.8)

        let result = try IncrementalScan.update(snapshot)

        #expect(result.fellBackToFullScan == nil)
        #expect(result.snapshot.root.node(atPath: fresh.path) != nil)
        expectMatchesFullScan(result.snapshot, root, "new directory")
    }

    @Test("an untouched tree needs no rescanning at all")
    func detectsNoChanges() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }

        Thread.sleep(forTimeInterval: 0.6)
        let snapshot = scan(root)
        Thread.sleep(forTimeInterval: 0.8)

        let result = try IncrementalScan.update(snapshot)

        #expect(result.rescanned == 0)
        #expect(result.delta == 0)
        #expect(result.snapshot.totalSize == snapshot.totalSize)
    }

    @Test("falls back to a full scan when the snapshot has no journal position")
    func fallsBackWithoutPosition() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }

        let stale = Snapshot(
            root: DiskScanner().scan(path: root.path),
            rootPath: root.path,
            journalPosition: 0
        )
        let result = try IncrementalScan.update(stale)

        #expect(result.fellBackToFullScan == .noPosition)
        expectMatchesFullScan(result.snapshot, root, "fallback")
    }

    @Test("rescans a subtree once when several paths inside it changed")
    func collapsesOverlappingPaths() {
        let paths: Set<String> = [
            "/work/project",
            "/work/project/build",
            "/work/project/build/objects",
            "/work/other",
        ]
        #expect(IncrementalScan.topmost(paths) == ["/work/other", "/work/project"])
    }

    @Test("events for unknown directories and descendants rescan the root once")
    func coalescesResolvedTargets() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = scan(root)
        let originalSize = snapshot.totalSize
        try FileManager.default.removeItem(at: root.appendingPathComponent("b"))
        let resolved = IncrementalScan.realPath(root.path)

        let result = try IncrementalScan.refresh(
            snapshot, options: snapshot.options,
            outcome: .changed(directories: ["\(resolved)/0-deleted", "\(resolved)/1-deleted", "\(resolved)/a/deep"]),
            position: snapshot.journalPosition
        )

        #expect(result.rescanned == 1)
        #expect(result.fellBackToFullScan == .rootChanged)
        #expect(result.delta == result.snapshot.totalSize - originalSize)
        #expect(result.delta < 0)
        expectMatchesFullScan(result.snapshot, root, "coalesced root rescan")
    }

    @Test("a partial size collapse is verified by a full scan")
    func verifiesLargeDrop() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let large = root.appendingPathComponent("a/large.bin")
        try Data(repeating: 1, count: 2_000_000).write(to: large)
        let snapshot = scan(root)
        try FileManager.default.removeItem(at: large)
        let resolved = IncrementalScan.realPath(root.path)

        let result = try IncrementalScan.refresh(
            snapshot, options: snapshot.options, outcome: .changed(directories: ["\(resolved)/a"]),
            position: snapshot.journalPosition
        )

        #expect(result.fellBackToFullScan == .sizeCollapsed)
        expectMatchesFullScan(result.snapshot, root, "verified large deletion")
    }

    @Test("a populated subtree becoming unreadable aborts the update", .enabled(if: geteuid() != 0))
    func rejectsLossOfAccess() throws {
        let root = try makeTree()
        let nested = root.appendingPathComponent("a/deep")
        defer {
            _ = chmod(nested.path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }
        let snapshot = scan(root)
        let size = snapshot.totalSize
        try #require(chmod(nested.path, 0) == 0)
        let resolved = IncrementalScan.realPath(root.path)

        #expect(throws: UpdateError.self) {
            try IncrementalScan.refresh(
                snapshot, options: snapshot.options, outcome: .changed(directories: ["\(resolved)/a"]),
                position: snapshot.journalPosition
            )
        }
        #expect(snapshot.totalSize == size)
    }

    @Test("path coalescing handles the root and siblings with a common prefix")
    func coalescesRootAndPrefixedPaths() {
        let paths: Set = ["/work", "/work-old", "/work/build"]
        #expect(IncrementalScan.topmost(paths) == ["/work", "/work-old"])
        #expect(IncrementalScan.topmost(paths.union(["/"])) == ["/"])
    }
}

extension IncrementalScanTests {

    @Test("a build directory and everything under it collapse to one rescan")
    func collapsesDeeplyNestedChanges() {
        // What a build actually produces: the directory plus every object
        // directory inside it, each reported separately by the journal.
        var paths: Set<String> = ["/work/app/.build"]
        for module in ["Core", "UI", "Tests"] {
            paths.insert("/work/app/.build/debug/\(module).build")
            for object in 0 ..< 3 {
                paths.insert("/work/app/.build/debug/\(module).build/object-\(object)")
            }
        }
        paths.insert("/work/other")

        let collapsed = IncrementalScan.topmost(paths)

        // Rescanning the outermost directory covers all of it; doing each one
        // separately re-walks the same files a dozen times over.
        #expect(collapsed == ["/work/app/.build", "/work/other"])
    }

    @Test("paths reported with a trailing separator still collapse")
    func collapsesPathsWithTrailingSlash() {
        // FSEvents reports directories as "/path/to/dir/", and a prefix test
        // that ignores that treats every nested path as unrelated.
        let paths: Set<String> = [
            "/work/app/.build",
            "/work/app/.build/debug",
            "/work/app/.build/debug/Core.build",
        ]
        #expect(IncrementalScan.topmost(paths) == ["/work/app/.build"])
    }
}
