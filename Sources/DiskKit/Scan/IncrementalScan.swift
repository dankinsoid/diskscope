import Foundation

/// Brings a saved scan up to date by rescanning only what changed.
///
/// A full scan of a disk takes minutes, almost all of it spent re-measuring
/// directories nothing has touched. The filesystem already knows which paths
/// changed, so the work is proportional to the changes rather than to the disk.
public enum IncrementalScan {

    /// Resolves every symlink in a path, including the ones Foundation keeps.
    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    public struct Result: Sendable {
        public let snapshot: Snapshot

        /// Directories re-measured.
        public let rescanned: Int

        /// Change in total size since the previous scan.
        public let delta: Int64

        /// Why the update needed a full scan.
        public let fellBackToFullScan: ChangeJournal.Outcome.Reason?
    }

    /// Updates `snapshot` in place of rescanning everything.
    ///
    /// Falls back to a full scan when the journal cannot answer — too much has
    /// changed, events were dropped, or the snapshot predates the tracking.
    public static func update(
        _ snapshot: Snapshot,
        options: ScanOptions = ScanOptions(),
        journalLimit: Int = 20_000,
        report: ((String) -> Void)? = nil
    ) throws -> Result {
        // Events arriving during journal replay must remain eligible next time.
        let position = ChangeJournal.currentPosition()
        return try refresh(
            snapshot, options: options,
            outcome: ChangeJournal.changes(
                under: snapshot.rootPath, since: snapshot.journalPosition, limit: journalLimit
            ),
            position: position, report: report
        )
    }

    static func refresh(
        _ snapshot: Snapshot,
        options: ScanOptions,
        outcome: @autoclosure () -> ChangeJournal.Outcome,
        position: UInt64,
        report: ((String) -> Void)? = nil
    ) throws -> Result {
        let root = snapshot.rootPath
        let initialRoot = try directoryStatus(root)
        let previousSize = snapshot.totalSize

        let result: Result
        switch outcome() {
        case .unusable(let reason):
            result = try fullScan(snapshot, options: options, previousSize: previousSize, reason: reason)
        case .changed(let paths):
            let targets = targets(for: paths, in: snapshot)
            if !paths.isEmpty, targets.isEmpty || targets == [snapshot.root.path] {
                result = try fullScan(snapshot, options: options, previousSize: previousSize, reason: .rootChanged)
            } else {
                let partial = try rescan(targets, in: snapshot, options: options, position: position, report: report)
                if collapsed(partial.totalSize, from: previousSize) {
                    result = try fullScan(snapshot, options: options, previousSize: previousSize, reason: .sizeCollapsed)
                } else {
                    result = Result(
                        snapshot: partial, rescanned: targets.count,
                        delta: partial.totalSize - previousSize, fellBackToFullScan: nil
                    )
                }
            }
        }

        let finalRoot = try directoryStatus(root)
        guard finalRoot.st_dev == initialRoot.st_dev, finalRoot.st_ino == initialRoot.st_ino else {
            throw UpdateError.rootChanged(root)
        }
        if collapsed(result.snapshot.totalSize, from: previousSize),
           result.snapshot.totalSize <= 0 || !result.snapshot.unreadablePaths.isEmpty {
            throw UpdateError.sizeCollapsed(root, previousSize, result.snapshot.totalSize)
        }
        return result
    }

    private static func collapsed(_ size: Int64, from previousSize: Int64) -> Bool {
        previousSize > 0 && size <= previousSize / 10
    }

    private static func rescan(
        _ targets: [String],
        in snapshot: Snapshot,
        options: ScanOptions,
        position: UInt64,
        report: ((String) -> Void)?
    ) throws -> Snapshot {
        let scanner = DiskScanner(options: options)
        for path in targets {
            guard let node = snapshot.root.node(atPath: path) else {
                preconditionFailure("Rescan targets must be disjoint nodes in the snapshot")
            }
            report?("\(node.path) (\(node.size.formattedBytes()))")
            try replace(node, using: scanner)
        }

        return Snapshot(
            root: snapshot.root,
            rootPath: snapshot.rootPath,
            options: options,
            duration: snapshot.duration,
            volume: VolumeInfo(path: snapshot.rootPath),
            journalPosition: position
        )
    }

    // MARK: - Rescanning one directory

    private static func replace(_ node: Node, using scanner: DiskScanner) throws {
        let path = node.path
        var status = stat()
        if lstat(path, &status) != 0 {
            let code = errno
            guard code == ENOENT else { throw UpdateError.statFailed(path, code) }
            node.detachFromParent()
            return
        }
        guard status.st_mode & S_IFMT == S_IFDIR else {
            throw UpdateError.rootChanged(path)
        }

        let fresh = scanner.scan(path: path)
        try validateRead(fresh, replacing: node)
        let sizeDelta = fresh.size - node.size
        let fileDelta = fresh.fileCount - node.fileCount

        node.children = fresh.children
        for child in node.children { child.parent = node }
        node.size = fresh.size
        node.fileCount = fresh.fileCount
        node.modified = fresh.modified
        node.accessed = fresh.accessed
        node.error = fresh.error

        propagate(sizeDelta: sizeDelta, fileDelta: fileDelta, from: node)
    }

    private static func validateRead(_ fresh: Node, replacing previous: Node) throws {
        if let error = fresh.error {
            throw UpdateError.readFailed(fresh.path, error)
        }

        var lostData: (String, ScanError)?
        fresh.walk(descend: { _ in lostData == nil }) { node in
            guard lostData == nil, let error = node.error,
                  let old = previous.node(atPath: node.path), old.fileCount > node.fileCount || old.size > node.size
            else { return }
            lostData = (node.path, error)
        }
        if let (path, error) = lostData {
            throw UpdateError.readFailed(path, error)
        }
    }

    private static func directoryStatus(_ path: String) throws -> stat {
        guard !path.isEmpty else { throw UpdateError.allVolumes }
        var status = stat()
        guard stat(path, &status) == 0 else { throw UpdateError.statFailed(path, errno) }
        guard status.st_mode & S_IFMT == S_IFDIR else { throw UpdateError.rootChanged(path) }
        return status
    }

    /// Applies a change in size to every ancestor, so totals stay consistent.
    private static func propagate(sizeDelta: Int64, fileDelta: Int, from node: Node) {
        guard sizeDelta != 0 || fileDelta != 0 else { return }
        var ancestor = node.parent
        while let current = ancestor {
            current.size += sizeDelta
            current.fileCount += fileDelta
            ancestor = current.parent
        }
    }

    // MARK: - Choosing what to rescan

    /// Drops paths already covered by another, so a subtree is scanned once.
    static func topmost(_ paths: Set<String>) -> [String] {
        paths.sorted().filter { path in
            var parent = path
            while let separator = parent.lastIndex(of: "/"), parent != "/" {
                parent = separator == parent.startIndex ? "/" : String(parent[..<separator])
                if paths.contains(parent) { return false }
            }
            return true
        }
    }

    private static func targets(for paths: Set<String>, in snapshot: Snapshot) -> [String] {
        let root = snapshot.root.path
        let resolved = realPath(snapshot.rootPath)
        let prefix = resolved == "/" ? "/" : resolved + "/"

        let targets = paths.compactMap { path -> String? in
            if path == resolved { return root }
            guard path.hasPrefix(prefix) else { return nil }
            let suffix = path.dropFirst(prefix.count)
            var candidate = (root == "/" ? "/" : root + "/") + suffix
            while candidate != root {
                if snapshot.root.node(atPath: candidate)?.isDirectory == true { return candidate }
                guard let separator = candidate.lastIndex(of: "/") else { break }
                candidate = separator == candidate.startIndex ? "/" : String(candidate[..<separator])
            }
            return root
        }

        // Unknown paths can map to the same ancestor as another event.
        return topmost(Set(targets))
    }

    private static func fullScan(
        _ previous: Snapshot,
        options: ScanOptions,
        previousSize: Int64,
        reason: ChangeJournal.Outcome.Reason
    ) throws -> Result {
        let root = previous.rootPath
        let position = ChangeJournal.currentPosition()
        let scanner = DiskScanner(options: options)
        let started = Date()
        let tree = scanner.scan(path: root)
        try validateRead(tree, replacing: previous.root)

        return Result(
            snapshot: Snapshot(
                root: tree,
                rootPath: root,
                options: options,
                duration: Date().timeIntervalSince(started),
                volume: VolumeInfo(path: root),
                journalPosition: position
            ),
            rescanned: 1,
            delta: tree.size - previousSize,
            fellBackToFullScan: reason
        )
    }
}

enum UpdateError: Error, CustomStringConvertible {
    case allVolumes
    case statFailed(String, Int32)
    case rootChanged(String)
    case readFailed(String, ScanError)
    case sizeCollapsed(String, Int64, Int64)

    var description: String {
        switch self {
        case .allVolumes:
            "refresh an all-volumes snapshot with 'dscope scan --all-volumes --save'"
        case let .statFailed(path, code):
            "cannot check '\(path)': \(String(cString: strerror(code)))"
        case let .rootChanged(path):
            "directory '\(path)' changed identity or is no longer a directory"
        case let .readFailed(path, error):
            "cannot refresh '\(path)': \(error)"
        case let .sizeCollapsed(path, previous, measured):
            "cannot verify size drop at '\(path)' from \(previous.formattedBytes()) to \(measured.formattedBytes())"
        }
    }
}
