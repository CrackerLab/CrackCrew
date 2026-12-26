import Foundation
import Synchronization

public struct ModelOption: Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var displayName: String
    public var group: String?
    public var supportedEfforts: [String]? = nil
}

struct DriverModelCatalog: Equatable, Sendable {
    var options: [ModelOption] = []
    var defaultModelId: String? = nil
    var defaultReasoningEffort: String? = nil
    var lastUpdated: Date? = nil
    var isLoading: Bool = false
    var codexInventory: CodexInventory? = nil
}

/// Discovers real available models & default configurations from local CLIs
/// (`agy models`, `~/.codex/models_cache.json` + `~/.codex/config.toml`, `opencode models`)
/// completely asynchronously off MainActor.
public final class ModelCatalogService: Sendable {
    public static let shared = ModelCatalogService()

    private let cache = Mutex<[DriverType: DriverModelCatalog]>([:])

    private init() {}

    func cachedCatalog(for driver: DriverType) -> DriverModelCatalog {
        cache.withLock { $0[driver] ?? DriverModelCatalog() }
    }

    func fetchCatalog(
        for driver: DriverType,
        binaryOverride: String = "",
        forceRefresh: Bool = false,
        codexPaths: [String] = []
    ) async -> DriverModelCatalog {
        if !forceRefresh && driver != .codexCLI {
            let existing = cachedCatalog(for: driver)
            if !existing.options.isEmpty,
               let updated = existing.lastUpdated,
               Date().timeIntervalSince(updated) < 300 {
                return existing
            }
        }

        let inventory = driver == .codexCLI ? await CodexRuntime.shared.inventory(refresh: forceRefresh, pinnedPaths: codexPaths + [binaryOverride]) : nil
        let catalog: DriverModelCatalog = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                let result: DriverModelCatalog
                switch driver {
                case .agyCLI:
                    result = discoverAgyModels(binaryOverride: binaryOverride)
                case .codexCLI:
                    result = discoverCodexModels(inventory: inventory)
                case .opencodeCLI:
                    result = discoverOpenCodeModels(binaryOverride: binaryOverride)
                case .openAIAPI:
                    result = DriverModelCatalog(
                        options: [
                            ModelOption(id: "deepseek-chat", displayName: "DeepSeek Chat", group: "DeepSeek"),
                            ModelOption(id: "deepseek-reasoner", displayName: "DeepSeek Reasoner", group: "DeepSeek"),
                            ModelOption(id: "MiniMax-M4", displayName: "MiniMax M4", group: "MiniMax"),
                            ModelOption(id: "gpt-4o", displayName: "GPT-4o", group: "OpenAI")
                        ],
                        defaultModelId: nil,
                        lastUpdated: Date(),
                        isLoading: false
                    )
                case .customCLI:
                    result = DriverModelCatalog(options: [], defaultModelId: nil, lastUpdated: Date(), isLoading: false)
                }

                cache.withLock { $0[driver] = result }
                continuation.resume(returning: result)
            }
        }
        return catalog
    }

    /// Formats a raw model ID into a concise, readable label for menus & badges.
    public func friendlyLabel(for rawId: String, driver: DriverType? = nil) -> String {
        let trimmed = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "CLI 默认" }

        if let driver {
            let cat = cachedCatalog(for: driver)
            if let match = cat.options.first(where: { $0.id == trimmed }) {
                return match.displayName
            }
        } else {
            let allCats = cache.withLock { Array($0.values) }
            for cat in allCats {
                if let match = cat.options.first(where: { $0.id == trimmed }) {
                    return match.displayName
                }
            }
        }

        // Clean fallback formatting for slugs like "deepseek/deepseek-v4-pro" or "gpt-6.2-sol"
        if let slashIdx = trimmed.lastIndex(of: "/") {
            return String(trimmed[trimmed.index(after: slashIdx)...])
        }
        return trimmed
    }

    /// Filters available model options to prevent cross-provider mismatches on multi-vendor aggregators
    /// like OpenCode or single-endpoint OpenAI-compatible APIs (while allowing full switching on agy/codex).
    func filteredModelOptions(for agent: AgentConfig, from allOptions: [ModelOption], allowAllIfUnscoped: Bool = false) -> [ModelOption] {
        switch agent.driver {
        case .agyCLI, .codexCLI:
            return allOptions

        case .opencodeCLI:
            if agent.isFreeBuiltin == true && agent.isFreePoolAgent {
                let explicit = agent.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
                if !explicit.isEmpty {
                    let label = friendlyLabel(for: explicit, driver: .opencodeCLI)
                    return [ModelOption(id: explicit, displayName: label, group: "opencode")]
                }
                return []
            }
            if let lockedProvider = inferredOpenCodeProvider(for: agent) {
                let matched = allOptions.filter { opt in
                    let provider = opt.id.split(separator: "/", maxSplits: 1).first.map { String($0).lowercased() } ?? ""
                    return provider == lockedProvider
                }
                return matched
            }
            return allowAllIfUnscoped ? allOptions : []

        case .openAIAPI:
            let hint = "\(agent.apiBaseURL) \(agent.name) \(agent.handle) \(agent.modelId)".lowercased()
            if hint.contains("minimax") {
                return allOptions.filter { $0.id.lowercased().contains("minimax") }
            }
            if hint.contains("deepseek") {
                return allOptions.filter { $0.id.lowercased().contains("deepseek") }
            }
            if hint.contains("openai.com") || hint.contains("gpt") {
                return allOptions.filter { $0.id.lowercased().contains("gpt") }
            }
            let explicit = agent.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !explicit.isEmpty {
                return [ModelOption(id: explicit, displayName: explicit, group: nil)]
            }
            return allowAllIfUnscoped ? allOptions : []

        case .customCLI:
            return []
        }
    }

    /// Infers the single authenticated provider scope for an OpenCode member (e.g. "deepseek", "minimax", "opencode").
    func inferredOpenCodeProvider(for agent: AgentConfig) -> String? {
        let explicit = agent.modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let slashIdx = explicit.firstIndex(of: "/") {
            let prefix = String(explicit[..<slashIdx]).trimmingCharacters(in: .whitespaces)
            if !prefix.isEmpty { return prefix }
        }

        let identity = "\(agent.name) \(agent.handle)".lowercased()
        let mappings: [(keywords: [String], provider: String)] = [
            (["deepseek"], "deepseek"),
            (["minimax"], "minimax"),
            (["claude", "anthropic"], "anthropic"),
            (["qwen", "通义", "千问", "alibaba", "dashscope"], "alibaba"),
            (["kimi", "moonshot"], "moonshot"),
            (["glm", "智谱", "zhipu"], "zhipu"),
            (["gemini", "google"], "google"),
            (["openai", "gpt"], "openai"),
            (["opencode", "free", "免费"], "opencode")
        ]
        for entry in mappings {
            if entry.keywords.contains(where: { identity.contains($0) }) {
                return entry.provider
            }
        }
        return nil
    }

    /// Resolves the effective model ID that will be invoked if `agent.modelId` is empty.
    func effectiveModelId(for agent: AgentConfig) -> (modelId: String, isInheritedDefault: Bool) {
        let explicit = agent.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            return (explicit, false)
        }
        // OpenCode receives no --model for an inherited choice. Catalog order
        // and a member's scoped menu cannot tell us what the CLI will use.
        if let def = cachedCatalog(for: agent.driver).defaultModelId, !def.isEmpty {
            return (def, true)
        }
        return ("", true)
    }

    /// Returns the reasoning effort levels actually supported by this driver / model.
    func supportedReasoningEfforts(for driver: DriverType, modelId: String) -> [String] {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        switch driver {
        case .agyCLI:
            return ["low", "medium", "high", "xhigh", "max"]
        case .codexCLI:
            let cat = cachedCatalog(for: .codexCLI)
            let targetId = trimmed.isEmpty ? (cat.defaultModelId ?? "") : trimmed
            if let opt = cat.options.first(where: { $0.id == targetId }),
               let levels = opt.supportedEfforts, !levels.isEmpty {
                return levels
            }
            return ["low", "medium", "high", "xhigh", "max", "ultra"]
        case .opencodeCLI:
            return ["low", "medium", "high", "max"]
        case .openAIAPI, .customCLI:
            return []
        }
    }

    /// Resolves the effective reasoning effort for an agent (explicit override vs CLI default / model suffix).
    func effectiveReasoningEffort(for agent: AgentConfig) -> (level: String, isDefault: Bool) {
        let explicit = (agent.reasoningEffort ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            return (explicit, false)
        }
        switch agent.driver {
        case .agyCLI:
            let model = effectiveModelId(for: agent).modelId.lowercased()
            for suffix in ["xhigh", "high", "medium", "low", "max"] {
                if model.hasSuffix("-\(suffix)") {
                    return (suffix, true)
                }
            }
            return ("", true)
        case .codexCLI:
            if let def = cachedCatalog(for: .codexCLI).defaultReasoningEffort, !def.isEmpty {
                return (def, true)
            }
            return ("", true)
        case .opencodeCLI, .openAIAPI, .customCLI:
            return ("", true)
        }
    }

    public static func effortDisplayName(_ level: String) -> String {
        switch level.lowercased() {
        case "low": return "低 · Low"
        case "medium": return "中 · Medium"
        case "high": return "高 · High"
        case "xhigh": return "超高 · XHigh"
        case "max": return "极致 · Max"
        case "ultra": return "极限 · Ultra"
        default: return level
        }
    }

    public static func effortShortBadge(_ level: String) -> String {
        switch level.lowercased() {
        case "low": return "Low"
        case "medium": return "Med"
        case "high": return "High"
        case "xhigh": return "XHigh"
        case "max": return "Max"
        case "ultra": return "Ultra"
        default: return level
        }
    }

    // MARK: - 1. Antigravity CLI (`agy models`)

    private func discoverAgyModels(binaryOverride: String) -> DriverModelCatalog {
        var options: [ModelOption] = []

        if let bin = EnvironmentResolver.shared.resolveBinary(for: .agyCLI, overridePath: binaryOverride),
           let output = runQuickCLI(executable: bin, arguments: ["models"], timeoutSeconds: 8.0) {
            for rawLine in output.split(separator: "\n") {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !line.lowercased().hasPrefix("fetching") else { continue }
                let parts = line.split(separator: "\t", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
                guard let id = parts.first, !id.isEmpty, !id.contains(" ") else { continue }
                let label = parts.count > 1 && !parts[1].isEmpty ? parts[1] : id
                let group: String
                if id.hasPrefix("gemini-4-neon") {
                    group = "Gemini Neon"
                } else if id.hasPrefix("gemini-4-carbon") {
                    group = "Gemini Carbon"
                } else if id.hasPrefix("gemini-4-hydrogen") {
                    group = "Gemini Hydrogen"
                } else if id.hasPrefix("claude-") {
                    group = "Claude"
                } else {
                    group = "其他"
                }
                options.append(ModelOption(id: id, displayName: label, group: group))
            }
        }

        if options.isEmpty {
            // Instant fallback if offline or CLI timed out
            options = [
                ModelOption(id: "gemini-4-neon-high", displayName: "Gemini 4 Neon (High)", group: "Gemini Neon"),
                ModelOption(id: "gemini-4-neon-xhigh", displayName: "Gemini 4 Neon (XHigh)", group: "Gemini Neon"),
                ModelOption(id: "gemini-4-neon-medium", displayName: "Gemini 4 Neon (Medium)", group: "Gemini Neon"),
                ModelOption(id: "gemini-4-carbon-high", displayName: "Gemini 4 Carbon (High)", group: "Gemini Carbon"),
                ModelOption(id: "gemini-4-carbon-medium", displayName: "Gemini 4 Carbon (Medium)", group: "Gemini Carbon"),
                ModelOption(id: "gemini-4-hydrogen-high", displayName: "Gemini 4 Hydrogen (High)", group: "Gemini Hydrogen"),
                ModelOption(id: "claude-opus-5-5-high", displayName: "Claude Opus 5.5 (High)", group: "Claude"),
                ModelOption(id: "claude-sonnet-5-5-high", displayName: "Claude Sonnet 5.5 (High)", group: "Claude")
            ]
        }

        return DriverModelCatalog(
            options: options,
            defaultModelId: options.first?.id ?? "gemini-4-neon-high",
            lastUpdated: Date(),
            isLoading: false
        )
    }

    // MARK: - 2. Codex CLI (`~/.codex/config.toml` + `~/.codex/models_cache.json`)

    private func discoverCodexModels(inventory: CodexInventory?) -> DriverModelCatalog {
        let defaultModel = inventory?.defaultModel
        let defaultEffort = inventory?.defaultEffort
        var options: [ModelOption] = []
        var seen: Set<String> = []

        let cacheURL = CodexRuntime.home().appendingPathComponent("models_cache.json")
        if let data = try? Data(contentsOf: cacheURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let models = json["models"] as? [[String: Any]] {
            for item in models {
                let visibility = (item["visibility"] as? String ?? "list").lowercased()
                guard visibility == "list" else { continue }
                guard let slug = (item["slug"] as? String) ?? (item["id"] as? String),
                      !slug.isEmpty, !seen.contains(slug) else { continue }
                seen.insert(slug)
                let label = (item["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let levels = (item["supported_reasoning_levels"] as? [[String: Any]])?
                    .compactMap { $0["effort"] as? String }
                    .filter { !$0.isEmpty }
                options.append(ModelOption(
                    id: slug,
                    displayName: (label?.isEmpty == false) ? label! : slug,
                    group: "Codex",
                    supportedEfforts: (levels?.isEmpty == false) ? levels : nil
                ))
            }
        }

        if let def = defaultModel, !def.isEmpty, !seen.contains(def) {
            options.insert(ModelOption(id: def, displayName: def, group: "Codex"), at: 0)
            seen.insert(def)
        }

        if options.isEmpty {
            options = [
                ModelOption(id: "gpt-6.2-sol", displayName: "GPT-6.2-Sol", group: "Codex"),
                ModelOption(id: "gpt-6.2-astra", displayName: "GPT-6.2-Astra", group: "Codex"),
                ModelOption(id: "gpt-6-luna", displayName: "GPT-6-Luna", group: "Codex"),
                ModelOption(id: "gpt-6-sol", displayName: "GPT-6-Sol", group: "Codex")
            ]
        }

        return DriverModelCatalog(
            options: options,
            defaultModelId: defaultModel,
            defaultReasoningEffort: defaultEffort,
            lastUpdated: Date(),
            isLoading: false, codexInventory: inventory
        )
    }

    static func codexSettings(in root: URL) -> [String: String] {
        guard let text = try? String(contentsOf: root.appendingPathComponent("config.toml"), encoding: .utf8) else { return [:] }
        var settings: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            guard ["model", "model_reasoning_effort", "model_provider"].contains(key) else { continue }
            let value = line[line.index(after: equals)...].drop(while: \.isWhitespace)
            guard let quote = value.first, quote == "\"" || quote == "'",
                  let end = value.dropFirst().firstIndex(of: quote) else { continue }
            let parsed = String(value.dropFirst()[..<end])
            if !parsed.isEmpty { settings[key] = parsed }
        }
        return settings
    }

    // MARK: - 3. OpenCode CLI (`opencode models` + config default)

    private func discoverOpenCodeModels(binaryOverride: String) -> DriverModelCatalog {
        let defaultModel = readOpenCodeDefaultModel()
        var options: [ModelOption] = []
        if let bin = EnvironmentResolver.shared.resolveBinary(for: .opencodeCLI, overridePath: binaryOverride),
           let output = runQuickCLI(executable: bin, arguments: ["models"], timeoutSeconds: 6.0) {
            options = Self.openCodeOptions(from: output)
        }
        return DriverModelCatalog(options: options, defaultModelId: defaultModel, lastUpdated: Date())
    }

    static func openCodeOptions(from output: String) -> [ModelOption] {
        var primary = [ModelOption](), builtin = [ModelOption]()
        var seen = Set<String>()
        for row in output.split(whereSeparator: \.isNewline) {
            let id = row.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = id.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
                  parts[0].allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }),
                  !id.contains("//"), !id.hasSuffix("/"),
                  !id.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
                  seen.insert(id).inserted else { continue }
            let provider = String(parts[0])
            let option = ModelOption(id: id, displayName: "\(parts[1]) (\(provider))", group: provider)
            if provider.lowercased() == "opencode" { builtin.append(option) } else { primary.append(option) }
        }
        return primary + builtin
    }

    private func readOpenCodeDefaultModel() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".config/opencode/opencode.json"),
            home.appendingPathComponent(".config/opencode/config.json")
        ]
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let model = json["model"] as? String,
               !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return model.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    // MARK: - Subprocess Helper with Hard Timeout

    private func runQuickCLI(executable: String, arguments: [String], timeoutSeconds: TimeInterval) -> String? {
        var output = Data()
        do {
            let result = try Subprocess.run(executable: URL(fileURLWithPath: executable), arguments: arguments,
                                             environment: EnvironmentResolver.shared.resolvedEnvironment(),
                                             timeout: .seconds(timeoutSeconds), stdout: { output.append($0) })
            guard result.status == 0, !result.timedOut, !result.outputTruncated else { return nil }
            return String(data: output, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
