import Foundation
import Synchronization

/// Only a local CLI prerequisite. Neither the models cache nor a version number
/// establishes that a particular account has been granted a model.
struct CodexVersion: Comparable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let preview: Bool
    init(_ major: Int, _ minor: Int, _ patch: Int, preview: Bool = false) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.preview = preview
    }

    init?(output: String) {
        let fields = output.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, fields[0] == "codex-cli" || fields[0] == "codex" else { return nil }
        let build = fields[1].split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        let version = build[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        for suffix in [build, version] where suffix.count == 2 {
            guard suffix[1].split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ word in
                !word.isEmpty && word.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
                }
            }) else { return nil }
        }
        let components = version[0].split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3, components.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let a = Int(components[0]), let b = Int(components[1]), let c = Int(components[2]) else { return nil }
        self.init(a, b, c, preview: version.count > 1)
    }

    var description: String { "\(major).\(minor).\(patch)" + (preview ? " 预览版" : "") }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch, lhs.preview ? 0 : 1) <
        (rhs.major, rhs.minor, rhs.patch, rhs.preview ? 0 : 1)
    }

    // OpenAI Help Center 20001275, 2026-12-14. Don't infer minimum versions
    // for other IDs, provider aliases or future model families.
    static func minimum(for model: String) -> Self? {
        switch model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "gpt-6.3-astra": Self(0,177,1)
        case "gpt-6.2-astra", "gpt-6.2-sol": Self(0,166,0)
        default: nil
        }
    }
}

public struct CodexReadiness: Equatable, Sendable {
    public let path: String?
    public let version: String?
    public let model: String
    public let pinned: Bool
    public let issue: String?
    public let canUseAutomatic: Bool
    public let alternatives: [String]
    public var conciseIssue: String? {
        guard let issue else { return nil }
        if version != nil, let floor = CodexVersion.minimum(for: model) {
            return "用 ChatGPT 登录时，\(model) 需要 CLI \(floor) 或更新版本。"
        }
        if path == nil && pinned {
            return canUseAutomatic ? "已找到其他可用版本。可改用自动探测，或在成员设置中修改路径。" : "请在成员设置中检查 CLI 路径。"
        }
        return issue
    }

    public var summary: String {
        guard let path else { return pinned ? "指定的 Codex 路径不可用" : "没有找到 Codex CLI" }
        let location = if path.contains("/ChatGPT.app/") { "ChatGPT 内置" }
            else if path.contains("/Codex.app/") { "Codex 内置" }
            else { pinned ? "指定路径" : "独立安装" }
        return "Codex CLI \(version ?? "版本未知") · \(location)"
    }
}

struct CodexInventory: Equatable, Sendable {
    struct Installation: Equatable, Sendable {
        let path: String
        let version: CodexVersion?
    }
    let installations: [Installation]
    let defaultModel: String?
    let customProvider: Bool
    var defaultEffort: String? = nil
    var unavailable: Set<String> = []
    var aliases: [String: CodexVersion] = [:]

    var automatic: Installation? {
        // Preserve configured search order on equal versions. Prefer a release
        // over a preview at the same version. A failed probe is not "0.0.0".
        installations.max { a, b in
            guard let other = b.version else { return false }
            return a.version.map { $0 < other } ?? true
        }
    }

    func readiness(for agent: AgentConfig, choices: [ModelOption] = []) -> CodexReadiness {
        let explicit = agent.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = explicit.isEmpty ? (defaultModel ?? "") : explicit
        let raw = agent.binaryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let pinned = !raw.isEmpty
        let requested = pinned ? (raw as NSString).expandingTildeInPath : ""
        let selected: Installation?
        if !pinned {
            selected = automatic
        } else if let installed = installations.first(where: { $0.path == requested }) {
            selected = installed
        } else if !requested.hasPrefix("/") || unavailable.contains(requested) {
            selected = nil
        } else {
            // An explicit wrapper is user-controlled. Don't run it just to
            // populate a menu, or silently substitute another account's CLI.
            selected = Installation(path: requested, version: aliases[requested])
        }
        let minimum = customProvider ? nil : CodexVersion.minimum(for: model)
        var issue: String?
        if selected == nil {
            issue = pinned ? "指定的 Codex CLI 不可用。请检查成员路径或改用自动探测。" : "没有找到 Codex CLI，请检查安装位置。"
        } else if let v = selected?.version, let minimum, v < minimum {
            issue = "\(model) 使用 ChatGPT 账户时需要 Codex CLI \(minimum) 或以上，当前为 \(v)。"
        }
        let canUseAutomatic = pinned && issue != nil && automatic != nil &&
            (minimum.map { required in automatic?.version.map { $0 >= required } ?? false } ?? true)
        let alternatives = choices.compactMap { entry -> String? in
            guard issue != nil, entry.id != model, let v = selected?.version,
                  let needed = CodexVersion.minimum(for: entry.id), v >= needed else { return nil }
            return entry.id
        }
        return .init(path: selected?.path, version: selected?.version?.description, model: model, pinned: pinned,
                     issue: issue, canUseAutomatic: canUseAutomatic, alternatives: alternatives)
    }
}

/// Probe the installed Codex executables independently of the model list.
/// All file operations and child processes run off the main actor. A serial
/// queue coalesces startup and simultaneous requests from multiple rooms.
final class CodexRuntime: Sendable {
    static let standardPaths = [
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex").path,
        "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
        "/Applications/Codex.app/Contents/Resources/codex"
    ]
    static let shared = CodexRuntime()
    private let paths: [String]
    private let configDirectory: URL?
    private let probe: @Sendable (String, inout Bool) -> CodexVersion?
    private let queue = DispatchQueue(label: "CrackCrew.codex.versions", qos: .userInitiated)
    private struct Stamp: Equatable {
        let real: String
        let inode: UInt64
        let size: UInt64
        let modified: Date?
    }
    private struct Record {
        let stamp: Stamp
        let version: CodexVersion?
        let until: ContinuousClock.Instant
    }
    private let records = Mutex<[String: Record]>([:])

    init(paths: [String] = standardPaths, configDirectory: URL? = nil,
         probe: (@Sendable (String) -> CodexVersion?)? = nil) {
        self.paths = paths
        self.configDirectory = configDirectory
        if let probe {
            self.probe = { path, _ in probe(path) }
        } else {
            self.probe = Self.probeVersion
        }
    }

    static func home() -> URL {
        let custom = EnvironmentResolver.shared.cachedCodexHome ?? ""
        if custom.hasPrefix("/") { return URL(fileURLWithPath: custom, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
    }

    static func isExecutable(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            && !directory.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }

    /// A freshly replaced executable may be slow on first launch. Retry only
    /// a timed-out local --version, never an inference. A scan shares one
    /// extra attempt across all locations, even when multiple installs hang.
    private static func probeVersion(_ path: String, mayRetry: inout Bool) -> CodexVersion? {
        let env = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "LANG": "C", "NO_COLOR": "1",
                   "HOME": FileManager.default.homeDirectoryForCurrentUser.path]
        for timeout in [Duration.milliseconds(900), .milliseconds(1_500)] {
            var output = Data()
            guard let result = try? Subprocess.run(
                executable: URL(fileURLWithPath: path), arguments: ["--version"],
                directory: FileManager.default.temporaryDirectory, environment: env, timeout: timeout,
                stdout: { if output.count < 512 { output.append($0.prefix(512 - output.count)) } }
            ) else { return nil }
            if result.timedOut && mayRetry {
                mayRetry = false
                continue
            }
            guard !result.timedOut, !result.outputTruncated, result.status == 0, output.count < 512 else { return nil }
            return CodexVersion(output: String(decoding: output, as: UTF8.self))
        }
        return nil
    }

    private func installed(refresh: Bool) -> [CodexInventory.Installation] {
        dispatchPrecondition(condition: .onQueue(queue))
        let previous = records.withLock { $0 }
        var current: [String: Record] = [:]
        var found = [CodexInventory.Installation]()
        var mayRetry = true
        for path in paths where Self.isExecutable(path) {
            let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            let attrs = try? FileManager.default.attributesOfItem(atPath: real)
            let stamp = Stamp(real: real, inode: (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                              size: (attrs?[.size] as? NSNumber)?.uint64Value ?? 0, modified: attrs?[.modificationDate] as? Date)
            let record: Record
            if let alias = current[real] {
                record = alias
            } else if !refresh, let old = previous[real], old.stamp == stamp, .now < old.until {
                record = old
            } else {
                let version = probe(path, &mayRetry)
                record = Record(stamp: stamp, version: version, until: .now + .seconds(version == nil ? 10 : 300))
            }
            current[real] = record
            found.append(.init(path: path, version: record.version))
        }
        records.withLock { $0 = current }
        return found
    }

    func inventory(refresh: Bool = false, pinnedPaths: [String] = []) async -> CodexInventory {
        await withCheckedContinuation { resume in
            queue.async { [self] in
                let candidates = installed(refresh: refresh)
                if configDirectory == nil { _ = EnvironmentResolver.shared.resolvedEnvironment() }
                let root = configDirectory ?? Self.home()
                let settings = ModelCatalogService.codexSettings(in: root)
                let custom = settings["model_provider"].map { !$0.isEmpty && $0 != "openai" } ?? false
                var inventory = CodexInventory(installations: candidates, defaultModel: settings["model"],
                                               customProvider: custom, defaultEffort: settings["model_reasoning_effort"])
                let found = Set(candidates.map(\.path))
                inventory.unavailable = Set(paths).subtracting(found)
                let known = records.withLock { $0 }
                for raw in Set(pinnedPaths) {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let path = (trimmed as NSString).expandingTildeInPath
                    if found.contains(path) { continue }
                    guard Self.isExecutable(path) else {
                        inventory.unavailable.insert(path)
                        continue
                    }
                    // A symlink to an already measured CLI shares its result.
                    // A custom executable is never launched during discovery.
                    let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                    inventory.aliases[path] = known[real]?.version
                }
                resume.resume(returning: inventory)
            }
        }
    }
}

/// Recreate an action from a failure receipt, without storing a second copy of the prompt.
public struct CodexRejection: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let roomID: UUID
    public let agentID: String
    public let handle: String
    public let rejectedModel: String
    public let current: CodexReadiness?
    public let alternatives: [ModelOption]
    public let canRestore: Bool

    /// nil = unrelated error, empty = rejected without a usable model identifier.
    static func model(in text: String) -> String? {
        let tail = text.utf8.count > 8_192 ? String(text.prefix(2048)) + "\n" + text.suffix(2048) : text
        let english = "model is not supported when using Codex with a ChatGPT account"
        let identifier: Substring
        if let marker = tail.range(of: english, options: [.backwards, .caseInsensitive]) {
            let lead = tail[..<marker.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            guard lead.last == "'", let open = lead.dropLast().lastIndex(of: "'") else { return "" }
            identifier = lead[lead.index(after: open)..<lead.index(before: lead.endIndex)]
        } else if let marker = tail.range(of: "ChatGPT 账户当前不能使用 ", options: .backwards),
                  let end = tail[marker.upperBound...].firstIndex(of: "（") {
            identifier = tail[marker.upperBound..<end]
        } else {
            return nil
        }
        guard identifier.utf8.count <= 128, identifier.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                $0 == 45 || $0 == 46 || $0 == 95 || $0 == 47
        }) else { return "" }
        return String(identifier)
    }
}
