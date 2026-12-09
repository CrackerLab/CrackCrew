import Foundation

struct WorkspaceHistory {
    struct Round {
        let id: UUID
        let before: String
        let previous: String?
    }

    struct Change: Equatable {
        enum Kind: Equatable {
            case added
            case modified
            case deleted
        }

        let path: String
        let kind: Kind

        var isDeletion: Bool { kind == .deleted }
    }

    enum Failure: LocalizedError {
        case git(String)
        case noRound
        case conflicts([String])
        case verification

        var errorDescription: String? {
            switch self {
            case .git(let detail): return detail.isEmpty ? "Git 操作失败。" : detail
            case .noRound: return "当前没有可撤回的轮次。"
            case .conflicts(let paths): return "这些文件在该轮之后有改动，已保留：\(paths.prefix(5).joined(separator: "、"))"
            case .verification: return "工作区未通过恢复核对。已保留恢复点，可检查后重试。"
            }
        }
    }

    let directory: URL
    private let latest = "refs/crackcrew/latest"
    private let legacyImported = "refs/crackcrew/legacy-imported"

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
        try importLegacyRoundsIfNeeded()
        let id = UUID()
        let previous = try reference(latest)
        let seed = try previous ?? reference("HEAD")
        let tree = try workingTree(seededBy: seed)
        let commit = try makeCommit(tree: tree, parents: [], label: "CrackCrew before \(id.uuidString)")
        try git(["update-ref", pending(id), commit])
        return Round(id: id, before: commit, previous: previous)
    }

    func finish(_ round: Round) throws -> [Change] {
        let tree = try workingTree(seededBy: round.before)
        let changes = try changedPaths(from: round.before, to: tree)
        if !changes.isEmpty {
            let parents = [round.before] + (round.previous.map { [$0] } ?? [])
            let commit = try makeCommit(tree: tree, parents: parents, label: "CrackCrew after \(round.id.uuidString)")
            try git(["update-ref", latest, commit, round.previous ?? String(repeating: "0", count: commit.count)])
        }
        try git(["update-ref", "-d", pending(round.id), round.before])
        return changes
    }

    func hasUndo() -> Bool {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) else { return false }
        try? importLegacyRoundsIfNeeded()
        return (try? reference(latest)) != nil
    }

    func previewUndo() throws -> [Change] {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) else { return [] }
        try? importLegacyRoundsIfNeeded()
        guard let after = try reference(latest), let before = try reference(after + "^1") else { return [] }
        return try changedPaths(from: before, to: after)
    }

    @discardableResult
    func undo() throws -> [Change] {
        try importLegacyRoundsIfNeeded()
        guard let after = try reference(latest), let before = try reference(after + "^1") else {
            throw Failure.noRound
        }
        let changes = try changedPaths(from: before, to: after)
        guard !changes.isEmpty else { throw Failure.noRound }
        let current = try workingTree(seededBy: after)
        let paths = Set(changes.map(\.path))
        let changedLater = try changedPaths(from: after, to: current)
        var conflicts = changedLater.map(\.path).filter { path in
            if paths.contains(path) { return true }
            var ancestor = path as NSString
            while !ancestor.deletingLastPathComponent.isEmpty && ancestor.deletingLastPathComponent != ancestor as String {
                let parent = ancestor.deletingLastPathComponent
                if paths.contains(parent) { return true }
                ancestor = parent as NSString
            }
            return paths.contains { $0.hasPrefix(path + "/") }
        }
        for change in changes where change.isDeletion {
            let candidate = directory.appendingPathComponent(change.path)
            if (try? FileManager.default.attributesOfItem(atPath: candidate.path)) != nil {
                conflicts.append(change.path)
            }
        }
        guard conflicts.isEmpty else { throw Failure.conflicts(conflicts.sorted()) }

        let recovery = try makeCommit(tree: current, parents: [after], label: "CrackCrew before undo")
        try git(["update-ref", "refs/crackcrew/recovery", recovery])
        let pathspec = changes.reduce(into: Data()) { data, change in
            data.append(contentsOf: change.path.utf8)
            data.append(0)
        }
        _ = try usingIndex(seededBy: after) { index in
            try git(["--literal-pathspecs", "restore", "--source=\(before)", "--worktree",
                     "--pathspec-from-file=-", "--pathspec-file-nul"], index: index, input: pathspec)
        }
        let restored = try workingTree(seededBy: before)
        guard try changedPaths(from: before, to: restored).allSatisfy({ !paths.contains($0.path) }) else {
            throw Failure.verification
        }
        if let previous = try reference(after + "^2") {
            try git(["update-ref", latest, previous, after])
        } else {
            try git(["update-ref", "-d", latest, after])
        }
        return changes
    }

    private func importLegacyRoundsIfNeeded() throws {
        guard try reference(latest) == nil, try reference(legacyImported) == nil, let head = try reference("HEAD"),
              try string(["config", "--local", "--get", "user.email"], missingIsEmpty: true) == "local@glasscrew.app",
              try string(["config", "--local", "--get", "user.name"], missingIsEmpty: true) == "GlassCrew" else { return }
        let records = try string(["log", "--first-parent", "--format=%H%x09%P%x09%an%x09%ae%x09%s", head])
            .split(separator: "\n").reversed()
        var previous: String?
        var sourceParent = ""
        for record in records {
            let fields = record.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count == 5, fields[1] == sourceParent, fields[2] == "GlassCrew",
                  fields[3] == "local@glasscrew.app" else { return }
            defer { sourceParent = String(fields[0]) }
            let label = fields[4]
            if sourceParent.isEmpty {
                guard label == "init" else { return }
                continue
            }
            if label.hasPrefix("before-"), label.count > 7 { continue }
            guard (label.hasPrefix("after-") && label.count > 6) ||
                    ["attach files", "compress-context", "watchdog-pre-kill"].contains(label) else { return }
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
    }

    func preserveRecoveryPoint(label: String) throws {
        try initializeIfNeeded()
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
            try git(["add", "-A"], index: index)
            return try string(["write-tree"], index: index)
        }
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
        environment["GIT_INDEX_FILE"] = index?.path
        var output = Data()
        var errors = Data()
        let result = try Subprocess.run(executable: URL(fileURLWithPath: "/usr/bin/git"),
                                       arguments: ["-c", "user.name=CrackCrew", "-c", "user.email=local@crackcrew.app",
                                                   "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false"] + args,
                                       directory: directory, environment: environment, input: input,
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
