import Foundation
import Darwin

public struct WorkspaceHistory: Sendable {
    struct Round: Sendable {
        let id: UUID
        let before: String
        let beforeTree: String
        let previous: String?
    }

    public struct Change: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case added
            case modified
            case deleted
        }

        public let path: String
        public let kind: Kind

        public var isDeletion: Bool { kind == .deleted }
    }

    public struct UndoPreview: Equatable, Sendable {
        public let after: String
        let roundID: UUID?
        public let changes: [Change]
    }

    struct PendingUndo: Sendable {
        let preview: UndoPreview
        let recovery: String
    }

    enum Failure: LocalizedError {
        case git(String)
        case noRound
        case conflicts([String])
        case notWritable([String])
        case verification
        case stalePreview
        case pendingRecovery

        var errorDescription: String? {
            switch self {
            case .git(let detail): return detail.isEmpty ? "Git 操作失败。" : detail
            case .noRound: return "当前没有可撤回的轮次。"
            case .conflicts(let paths): return "这些文件在该轮之后有改动，已保留：\(paths.prefix(5).joined(separator: "、"))"
            case .notWritable(let paths): return "以下路径无法写入，本次没有更改文件：\(paths.prefix(5).joined(separator: "、"))"
            case .verification: return "工作区未通过恢复核对。已保留恢复点，可检查后重试。"
            case .stalePreview: return "检查点已更新。请重新查看文件清单后确认。"
            case .pendingRecovery: return "上一笔回退尚待恢复。请先重启应用以重试恢复；工作区中的后续修改会保留。"
            }
        }
    }

    let directory: URL
    private let latest = "refs/crackcrew/latest"
    private let legacyImported = "refs/crackcrew/legacy-imported"
    private let applyingUndo = "refs/crackcrew/undo-in-progress"

    var mayNeedUndoRecovery: Bool {
        let gitPath = directory.appendingPathComponent(".git")
        var directoryFlag: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitPath.path, isDirectory: &directoryFlag) else { return false }
        // Linked worktrees use a pointer file. Their refs may be in another directory.
        guard directoryFlag.boolValue else { return true }
        let fm = FileManager.default
        // Git can resolve journals that are stored in packed refs or in a reftable.
        return fm.fileExists(atPath: gitPath.appendingPathComponent(applyingUndo).path)
            || fm.fileExists(atPath: gitPath.appendingPathComponent("packed-refs").path)
            || fm.fileExists(atPath: gitPath.appendingPathComponent("reftable").path)
    }

    func initializeIfNeeded() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.appendingPathComponent(".git").path) { return }
        let ignore = directory.appendingPathComponent(".gitignore")
        if !fm.fileExists(atPath: ignore.path) {
            try Data(".agents/\n.claude/\n.opencode/\nGEMINI.md\nCLAUDE.md\n.DS_Store\n".utf8).write(to: ignore, options: .withoutOverwriting)
        }
        try git(["init", "-q"])
        try git(["add", "-A"])
        try git(["commit", "-q", "--allow-empty", "-m", "init"])
    }

    func begin() throws -> Round {
        try initializeIfNeeded()
        try ensureNoPendingUndo()
        let id = UUID()
        let previous = try latestRoundImportingLegacyIfNeeded()
        let seed = try previous ?? reference("HEAD")
        let tree = try workingTree(seededBy: seed)
        let commit = try makeCommit(tree: tree, parents: [], label: "CrackCrew before \(id.uuidString)")
        try git(["update-ref", pending(id), commit])
        return Round(id: id, before: commit, beforeTree: tree, previous: previous)
    }

    func finish(_ round: Round) throws -> [Change] {
        try ensureNoPendingUndo()
        let tree = try workingTree(seededBy: round.before)
        // Both trees were built from disk with independent indexes. Equal Git object IDs
        // mean a text-only turn needs no diff and must keep the last meaningful undo.
        let changes = tree == round.beforeTree ? [] : try changedPaths(from: round.before, to: tree)
        if !changes.isEmpty {
            let parents = [round.before] + (round.previous.map { [$0] } ?? [])
            let commit = try makeCommit(tree: tree, parents: parents, label: "CrackCrew after \(round.id.uuidString)")
            let expected = round.previous ?? String(repeating: "0", count: commit.count)
            // Publish the new undo and close this exact round together, or do neither.
            try updateRefs("update \(latest) \(commit) \(expected)\ndelete \(pending(round.id)) \(round.before)\n")
        } else {
            try git(["update-ref", "-d", pending(round.id), round.before])
        }
        return changes
    }

    func hasUndo() -> Bool {
        (try? undoPreview()) != nil
    }

    func previewUndo() throws -> [Change] {
        try undoPreview()?.changes ?? []
    }

    func undoPreview() throws -> UndoPreview? {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) else { return nil }
        try ensureNoPendingUndo()
        guard let after = try latestRoundImportingLegacyIfNeeded(),
              let before = try reference(after + "^1") else { return nil }
        let changes = try changedPaths(from: before, to: after)
        guard !changes.isEmpty else { return nil }
        let subject = try string(["show", "-s", "--format=%s", after])
        let roundID = subject.hasPrefix("CrackCrew after ")
            ? UUID(uuidString: String(subject.dropFirst("CrackCrew after ".count))) : nil
        return UndoPreview(after: after, roundID: roundID, changes: changes)
    }

    @discardableResult
    func undo() throws -> [Change] {
        guard let preview = try undoPreview() else { throw Failure.noRound }
        let undo = try startUndo(expectedAfter: preview.after)
        try commitUndo(undo)
        return undo.preview.changes
    }

    func startUndo(expectedAfter: String) throws -> PendingUndo {
        guard let preview = try undoPreview(), preview.after == expectedAfter,
              let before = try reference(preview.after + "^1") else { throw Failure.stalePreview }
        let after = preview.after
        let current = try workingTree(seededBy: after)
        let paths = Set(preview.changes.map(\.path))
        let changedLater = try changedPaths(from: after, to: current)
        var conflicts = Set(changedLater.map(\.path).filter { touches($0, paths: paths) })
        conflicts.formUnion(try occupiedDeletedPaths(preview.changes))
        guard conflicts.isEmpty else { throw Failure.conflicts(conflicts.sorted()) }
        try preflightWrites(for: preview.changes, paths: paths)

        let recovery = try makeCommit(tree: current, parents: [after], label: "CrackCrew before undo")
        try updateRefs("verify \(latest) \(after)\ncreate \(applyingUndo) \(recovery)\n")
        let undo = PendingUndo(preview: preview, recovery: recovery)
        do {
            try restore(paths: paths, from: before, seededBy: after)
            let restored = try workingTree(seededBy: before)
            guard try changedPaths(from: before, to: restored).allSatisfy({ !touches($0.path, paths: paths) }) else {
                throw Failure.verification
            }
            return undo
        } catch let originalFailure {
            do { try compensateUndo(undo) }
            catch { throw Failure.pendingRecovery }
            throw originalFailure
        }
    }

    func commitUndo(_ undo: PendingUndo) throws {
        let after = undo.preview.after
        let advance: String
        if let previous = try reference(after + "^2") {
            advance = "update \(latest) \(previous) \(after)"
        } else {
            advance = "delete \(latest) \(after)"
        }
        try updateRefs("\(advance)\nupdate refs/crackcrew/recovery \(undo.recovery)\ndelete \(applyingUndo) \(undo.recovery)\n")
    }

    func recoverUndo(persistedAfter: String?) throws {
        guard let recovery = try reference(applyingUndo) else { return }
        guard let after = try reference(recovery + "^1"), let before = try reference(after + "^1"),
              try reference(latest) == after else { throw Failure.pendingRecovery }
        let preview = UndoPreview(after: after, roundID: nil, changes: try changedPaths(from: before, to: after))
        let undo = PendingUndo(preview: preview, recovery: recovery)
        if persistedAfter == after {
            try commitUndo(undo)
        } else {
            try compensateUndo(undo)
        }
    }

    func compensateUndo(_ undo: PendingUndo) throws {
        guard let before = try reference(undo.preview.after + "^1"),
              try reference(latest) == undo.preview.after else { throw Failure.pendingRecovery }
        let paths = Set(undo.preview.changes.map(\.path))
        let current = try workingTree(seededBy: undo.recovery)
        let changed = Set(try changedPaths(from: undo.recovery, to: current).map(\.path))
            .filter { touches($0, paths: paths) }
        let changedFromBefore = Set(try changedPaths(from: before, to: current).map(\.path))
        // Only compensate files whose working contents still match the version we restored.
        // A later editor write should block recovery instead of being replaced.
        let conflicts = changed.intersection(changedFromBefore)
        guard conflicts.isEmpty else { throw Failure.conflicts(conflicts.sorted()) }
        if !changed.isEmpty {
            try restore(paths: changed, from: undo.recovery, seededBy: current)
            let compensated = try workingTree(seededBy: undo.recovery)
            guard try changedPaths(from: undo.recovery, to: compensated).allSatisfy({ !touches($0.path, paths: paths) }) else {
                throw Failure.verification
            }
        }
        try git(["update-ref", "-d", applyingUndo, undo.recovery])
    }

    private func ensureNoPendingUndo() throws {
        if mayNeedUndoRecovery, try reference(applyingUndo) != nil { throw Failure.pendingRecovery }
    }

    private func updateRefs(_ commands: String) throws {
        try git(["update-ref", "--stdin"], input: Data(("start\n" + commands + "prepare\ncommit\n").utf8))
    }

    private func preflightWrites(for changes: [Change], paths: Set<String>) throws {
        let root = directory.resolvingSymlinksInPath()
        let removals = Set(changes.filter { $0.kind == .added }.map(\.path))
        let renamed = try caseAliases(in: paths)
        let protectedFlags = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)
        var checkedParents: [String: Bool] = [:]
        var blocked = Set<String>()

        // Git replaces directory entries, so a read-only file can still be restored
        // through a writable parent. Missing parent directories are created under the
        // nearest existing parent. An added file may also be replaced by an old directory.
        func canChangeEntry(_ path: String) -> Bool {
            var parent = (path as NSString).deletingLastPathComponent
            while true {
                if let checked = checkedParents[parent] { return checked }
                let url = parent.isEmpty ? root : root.appendingPathComponent(parent)
                var info = stat()
                let status = url.withUnsafeFileSystemRepresentation { name -> Int32 in
                    guard let name else { return EINVAL }
                    return Darwin.lstat(name, &info) == 0 ? 0 : errno
                }
                if status == 0 {
                    if info.st_mode & S_IFMT == S_IFDIR {
                        let writable = info.st_flags & protectedFlags == 0 && url.withUnsafeFileSystemRepresentation { name in
                            name.map { Darwin.access($0, W_OK | X_OK) == 0 } ?? false
                        }
                        checkedParents[parent] = writable
                        return writable
                    }
                    let removed = removals.contains(parent) ||
                        renamed[foldedCase(parent)]?.contains(where: removals.contains) == true
                    guard removed, info.st_flags & protectedFlags == 0 else { return false }
                } else if status != ENOENT && status != ENOTDIR {
                    return false
                }
                if parent.isEmpty { return false }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }

        func isProtected(_ path: String) -> Bool {
            let url = root.appendingPathComponent(path)
            var info = stat()
            return url.withUnsafeFileSystemRepresentation { name in
                guard let name, Darwin.lstat(name, &info) == 0 else { return false }
                return info.st_flags & protectedFlags != 0
            }
        }

        for change in changes where !canChangeEntry(change.path) || isProtected(change.path) {
            blocked.insert(change.path)
        }
        // A case-only directory rename also changes an entry in its own parent.
        for aliases in renamed.values {
            for path in aliases where !canChangeEntry(path) || isProtected(path) {
                blocked.insert(path)
            }
        }
        guard blocked.isEmpty else { throw Failure.notWritable(blocked.sorted()) }
    }

    private func restore(paths: Set<String>, from source: String, seededBy seed: String) throws {
        if let recased = try recasePathsIfNeeded(paths, from: source, seededBy: seed) {
            let remaining = Set(try changedPaths(from: recased, to: source).map(\.path))
                .filter { touches($0, paths: paths) }
            if !remaining.isEmpty { try restoreTrackedPaths(remaining, from: source, seededBy: recased) }
            return
        }
        try restoreTrackedPaths(paths, from: source, seededBy: seed)
    }

    private func restoreTrackedPaths(_ paths: Set<String>, from source: String, seededBy seed: String) throws {
        let pathspec = paths.filter { !hasAncestor($0, in: paths) }.sorted().reduce(into: Data()) { data, path in
            data.append(contentsOf: path.utf8)
            data.append(0)
        }
        _ = try usingIndex(seededBy: seed) { index in
            try git(["--literal-pathspecs", "restore", "--source=\(source)", "--worktree",
                     "--pathspec-from-file=-", "--pathspec-file-nul"], index: index, input: pathspec)
        }
    }

    private func recasePathsIfNeeded(_ paths: Set<String>, from source: String, seededBy seed: String) throws -> String? {
        let renamed = try caseAliases(in: paths)
        guard !renamed.isEmpty else { return nil }

        let wanted = try changedPaths(from: seed, to: source).filter { $0.kind == .added && touches($0.path, paths: paths) }
        let fm = FileManager.default
        var moved = false
        for entry in wanted {
            var parent = directory
            var prefix = ""
            for component in entry.path.split(separator: "/").map(String.init) {
                let desired = parent.appendingPathComponent(component)
                prefix = prefix.isEmpty ? component : prefix + "/" + component
                if let aliases = renamed[foldedCase(prefix)],
                   let names = try? fm.contentsOfDirectory(atPath: parent.path), !names.contains(component),
                   let existing = names.first(where: {
                       let name = $0
                       return aliases.contains { ($0 as NSString).lastPathComponent == name }
                   }) {
                    let old = parent.appendingPathComponent(existing)
                    let result = old.withUnsafeFileSystemRepresentation { oldBytes in
                        desired.withUnsafeFileSystemRepresentation { newBytes in
                            guard let oldBytes, let newBytes else { return Int32(-1) }
                            return Darwin.rename(oldBytes, newBytes)
                        }
                    }
                    guard result == 0 else { throw Failure.git("无法还原路径的大小写：\(prefix)") }
                    moved = true
                }
                parent = desired
            }
        }
        return moved ? try workingTree(seededBy: seed) : nil
    }

    private func caseAliases(in paths: Set<String>) throws -> [String: Set<String>] {
        guard paths.count > 1,
              try directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                .volumeSupportsCaseSensitiveNames == false else { return [:] }
        var knownSpellings: [String: Set<String>] = [:]
        for path in paths {
            var prefix = ""
            for component in path.split(separator: "/") {
                prefix = prefix.isEmpty ? String(component) : prefix + "/" + component
                knownSpellings[foldedCase(prefix), default: []].insert(prefix)
            }
        }
        return knownSpellings.filter { $0.value.count > 1 }
    }

    private func touches(_ path: String, paths: Set<String>) -> Bool {
        paths.contains(path) || hasAncestor(path, in: paths) || paths.contains { $0.hasPrefix(path + "/") }
    }

    private func hasAncestor(_ path: String, in paths: Set<String>) -> Bool {
        var candidate = (path as NSString).deletingLastPathComponent
        while !candidate.isEmpty {
            if paths.contains(candidate) { return true }
            candidate = (candidate as NSString).deletingLastPathComponent
        }
        return false
    }

    private func occupiedDeletedPaths(_ changes: [Change]) throws -> [String] {
        let added = Set(changes.filter { $0.kind == .added }.map(\.path))
        let fm = FileManager.default
        let caseSensitive = try directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames ?? true
        return try changes.filter(\.isDeletion).compactMap { change in
            let candidate = directory.appendingPathComponent(change.path)
            guard let attributes = try? fm.attributesOfItem(atPath: candidate.path) else { return nil }
            if !caseSensitive && added.contains(where: { $0.caseInsensitiveCompare(change.path) == .orderedSame }) {
                return nil
            }
            // A deleted file may have been intentionally replaced by a directory in this round.
            let prefix = change.path + "/"
            let descendants = added.filter { $0.hasPrefix(prefix) }
            guard attributes[.type] as? FileAttributeType == .typeDirectory, !descendants.isEmpty else { return change.path }
            for child in try fm.subpathsOfDirectory(atPath: candidate.path) {
                let path = prefix + child
                if !descendants.contains(path) && !descendants.contains(where: { $0.hasPrefix(path + "/") }) {
                    return change.path
                }
            }
            return nil
        }
    }

    private func latestRoundImportingLegacyIfNeeded() throws -> String? {
        if let previous = try reference(latest) { return previous }
        // Most repositories have no legacy identity. Avoid resolving the marker and HEAD
        // unless they actually qualify, and reuse the result in begin() and undoPreview().
        guard try string(["config", "--local", "--get", "user.email"], missingIsEmpty: true) == "local@glasscrew.app",
              try string(["config", "--local", "--get", "user.name"], missingIsEmpty: true) == "GlassCrew",
              try reference(legacyImported) == nil, let head = try reference("HEAD") else { return nil }
        let records = try string(["log", "--first-parent", "--format=%H%x09%P%x09%an%x09%ae%x09%s", head])
            .split(separator: "\n").reversed()
        var previous: String?
        var sourceParent = ""
        for record in records {
            let fields = record.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count == 5, fields[1] == sourceParent, fields[2] == "GlassCrew",
                  fields[3] == "local@glasscrew.app" else { return nil }
            defer { sourceParent = String(fields[0]) }
            let label = fields[4]
            if sourceParent.isEmpty {
                guard label == "init" else { return nil }
                continue
            }
            if label.hasPrefix("before-"), label.count > 7 { continue }
            guard (label.hasPrefix("after-") && label.count > 6) ||
                    ["attach files", "compress-context", "watchdog-pre-kill"].contains(label) else { return nil }
            let tree = try string(["rev-parse", String(fields[0]) + "^{tree}"])
            guard try !changedPaths(from: sourceParent, to: tree).isEmpty else { continue }
            let parents = [sourceParent] + (previous.map { [$0] } ?? [])
            previous = try makeCommit(tree: tree, parents: parents, label: "CrackCrew imported \(label)")
        }
        var updates = "create \(legacyImported) \(head)\n"
        if let previous {
            updates += "create \(latest) \(previous)\n"
        }
        try git(["update-ref", "--stdin"], input: Data(updates.utf8))
        return previous
    }

    func preserveRecoveryPoint(label: String) throws {
        try initializeIfNeeded()
        try ensureNoPendingUndo()
        let tree = try workingTree(seededBy: try reference(latest) ?? reference("HEAD"))
        let commit = try makeCommit(tree: tree, parents: [], label: label)
        try git(["update-ref", "refs/crackcrew/recovery", commit])
    }

    private func pending(_ id: UUID) -> String { "refs/crackcrew/pending/\(id.uuidString)" }

    private func usingIndex<T>(seededBy seed: String?, _ operation: (URL) throws -> T) throws -> T {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("crackcrew-index-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: index)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: index.path + ".lock"))
        }
        try git(["read-tree", seed ?? "--empty"], index: index)
        return try operation(index)
    }

    private func workingTree(seededBy seed: String?) throws -> String {
        try usingIndex(seededBy: seed) { index in
            try git(["-c", "core.ignorecase=false", "add", "-A"], index: index)
            if try directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                .volumeSupportsCaseSensitiveNames == false {
                try removeStaleCaseAliases(from: index)
            }
            return try string(["write-tree"], index: index)
        }
    }

    private func removeStaleCaseAliases(from index: URL) throws {
        let staged = try git(["ls-files", "-z"], index: index).split(separator: 0).map { bytes -> String in
            guard let path = String(data: bytes, encoding: .utf8) else { throw Failure.verification }
            return path
        }
        let candidates = Dictionary(grouping: staged, by: foldedCase)
        var namesByDirectory: [String: Set<String>] = [:]
        var stale = Data()
        for aliases in candidates.values where aliases.count > 1 {
            for path in aliases {
                var parent = directory
                for component in path.split(separator: "/") {
                    let parentPath = parent.path
                    if namesByDirectory[parentPath] == nil {
                        namesByDirectory[parentPath] = Set(try FileManager.default.contentsOfDirectory(atPath: parentPath))
                    }
                    guard namesByDirectory[parentPath]?.contains(String(component)) == true else {
                        stale.append(contentsOf: path.utf8)
                        stale.append(0)
                        break
                    }
                    parent.appendPathComponent(String(component))
                }
            }
        }
        if !stale.isEmpty {
            try git(["update-index", "--force-remove", "-z", "--stdin"], index: index, input: stale)
        }
    }

    private func foldedCase(_ path: String) -> String {
        path.folding(options: .caseInsensitive, locale: nil)
    }

    private func makeCommit(tree: String, parents: [String], label: String) throws -> String {
        try string(["commit-tree", tree] + parents.flatMap { ["-p", $0] } + ["-m", label])
    }

    private func changedPaths(from before: String, to after: String) throws -> [Change] {
        let bytes = try git(["diff-tree", "--no-commit-id", "--name-status", "-r", "--no-renames", "-z", before, after])
        let fields = bytes.split(separator: 0)
        guard fields.count.isMultiple(of: 2) else { throw Failure.verification }
        return try stride(from: 0, to: fields.count, by: 2).map { position in
            guard let path = String(data: fields[position + 1], encoding: .utf8) else { throw Failure.verification }
            let code = fields[position].first
            let kind: Change.Kind
            if code == UInt8(ascii: "A") {
                kind = .added
            } else if code == UInt8(ascii: "D") {
                kind = .deleted
            } else {
                kind = .modified
            }
            return Change(path: path, kind: kind)
        }
    }

    private func reference(_ name: String) throws -> String? {
        let value = try string(["rev-parse", "--verify", "--quiet", name], missingIsEmpty: true)
        return value.isEmpty ? nil : value
    }

    private func string(_ args: [String], index: URL? = nil, missingIsEmpty: Bool = false) throws -> String {
        String(decoding: try git(args, index: index, missingIsEmpty: missingIsEmpty), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    private func git(_ args: [String], index: URL? = nil, input: Data? = nil, missingIsEmpty: Bool = false) throws -> Data {
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES"] {
            environment.removeValue(forKey: key)
        }
        var output = Data()
        var errors = Data()
        let result = try Subprocess.run(executable: URL(fileURLWithPath: "/usr/bin/git"),
                                       arguments: ["-c", "user.name=CrackCrew", "-c", "user.email=local@crackcrew.app",
                                                   "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false"] + args,
                                       directory: directory, environment: environment, trustedGitIndex: index, input: input,
                                       timeout: .seconds(60), stdout: { output.append($0) }, stderr: { errors.append($0) })
        if result.timedOut { throw Failure.git("Git 操作超时。") }
        if missingIsEmpty && result.status == 1 && !result.outputTruncated { return Data() }
        guard result.status == 0, !result.outputTruncated else {
            let detail = String(decoding: errors.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure.git(detail)
        }
        return output
    }
}
