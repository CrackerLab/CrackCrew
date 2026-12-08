import Foundation

struct ModelOption: Identifiable, Equatable, Hashable {
    var id: String
    var displayName: String
    var group: String?
    var supportedEfforts: [String]? = nil
}

struct DriverModelCatalog: Equatable {
    var options: [ModelOption] = []
    var defaultModelId: String? = nil
    var defaultReasoningEffort: String? = nil
    var lastUpdated: Date? = nil
    var isLoading: Bool = false
}

/// Discovers real available models & default configurations from local CLIs
/// (`agy models`, `~/.codex/models_cache.json` + `~/.codex/config.toml`, `opencode models`)
/// completely asynchronously off MainActor.
final class ModelCatalogService: @unchecked Sendable {
    static let shared = ModelCatalogService()

    private let lock = NSLock()
    private var cache: [DriverType: DriverModelCatalog] = [:]

    private init() {}

    func cachedCatalog(for driver: DriverType) -> DriverModelCatalog {
        lock.lock()
        defer { lock.unlock() }
        return cache[driver] ?? DriverModelCatalog()
    }

    func fetchCatalog(
        for driver: DriverType,
        binaryOverride: String = "",
        forceRefresh: Bool = false
    ) async -> DriverModelCatalog {
        if !forceRefresh {
            let existing = cachedCatalog(for: driver)
            if !existing.options.isEmpty,
               let updated = existing.lastUpdated,
               Date().timeIntervalSince(updated) < 300 {
                return existing
            }
        }

        let catalog: DriverModelCatalog = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                let result: DriverModelCatalog
                switch driver {
                case .agyCLI:
                    result = discoverAgyModels(binaryOverride: binaryOverride)
                case .codexCLI:
                    result = discoverCodexModels()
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

                lock.lock()
                cache[driver] = result
                lock.unlock()
                continuation.resume(returning: result)
            }
        }
        return catalog
    }

    /// Formats a raw model ID into a concise, readable label for menus & badges.
    func friendlyLabel(for rawId: String, driver: DriverType? = nil) -> String {
        let trimmed = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "CLI 默认" }

        if let driver {
            let cat = cachedCatalog(for: driver)
            if let match = cat.options.first(where: { $0.id == trimmed }) {
                return match.displayName
            }
        } else {
            lock.lock()
            let allCats = Array(cache.values)
            lock.unlock()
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
            if agent.isFreeBuiltin == true {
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
        if agent.driver == .opencodeCLI {
            let scoped = filteredModelOptions(for: agent, from: cachedCatalog(for: .opencodeCLI).options)
            if let def = cachedCatalog(for: .opencodeCLI).defaultModelId,
               scoped.contains(where: { $0.id == def }) {
                return (def, true)
            }
            if let firstScoped = scoped.first {
                return (firstScoped.id, true)
            }
        }
        if let def = cachedCatalog(for: agent.driver).defaultModelId, !def.isEmpty {
            return (def, true)
        }
        if agent.driver == .codexCLI, let tomlModel = readCodexDefaultModelFromConfig() {
            return (tomlModel, true)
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
            let targetId = trimmed.isEmpty ? (cat.defaultModelId ?? readCodexDefaultModelFromConfig() ?? "") : trimmed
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
            if let tomlDef = readCodexDefaultReasoningEffortFromConfig(), !tomlDef.isEmpty {
                return (tomlDef, true)
            }
            return ("", true)
        case .opencodeCLI, .openAIAPI, .customCLI:
            return ("", true)
        }
    }

    static func effortDisplayName(_ level: String) -> String {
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

    static func effortShortBadge(_ level: String) -> String {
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

    private func discoverCodexModels() -> DriverModelCatalog {
        let defaultModel = readCodexDefaultModelFromConfig()
        let defaultEffort = readCodexDefaultReasoningEffortFromConfig()
        var options: [ModelOption] = []
        var seen: Set<String> = []

        let cacheURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/models_cache.json")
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
            isLoading: false
        )
    }

    func readCodexDefaultModelFromConfig() -> String? {
        readCodexTopLevelConfigValue(forKey: "model")
    }

    func readCodexDefaultReasoningEffortFromConfig() -> String? {
        readCodexTopLevelConfigValue(forKey: "model_reasoning_effort")
    }

    private func readCodexTopLevelConfigValue(forKey targetKey: String) -> String? {
        let configURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/config.toml")
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return nil }
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // Stop at first [section] header so we only read top-level keys
            if line.hasPrefix("[") { break }
            if line.hasPrefix("#") || line.isEmpty { continue }
            if line.hasPrefix(targetKey) {
                let parts = line.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let key = parts[0].trimmingCharacters(in: .whitespaces)
                guard key == targetKey else { continue }
                var val = parts[1].trimmingCharacters(in: .whitespaces)
                if let commentIdx = val.firstIndex(of: "#") {
                    val = String(val[..<commentIdx]).trimmingCharacters(in: .whitespaces)
                }
                val = val.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if !val.isEmpty { return val }
            }
        }
        return nil
    }

    // MARK: - 3. OpenCode CLI (`opencode models` + config default)

    private func discoverOpenCodeModels(binaryOverride: String) -> DriverModelCatalog {
        let defaultModel = readOpenCodeDefaultModel()
        var primaryOptions: [ModelOption] = []
        var builtinOptions: [ModelOption] = []
        var seen: Set<String> = []

        if let bin = EnvironmentResolver.shared.resolveBinary(for: .opencodeCLI, overridePath: binaryOverride),
           let output = runQuickCLI(executable: bin, arguments: ["models"], timeoutSeconds: 6.0) {
            for rawLine in output.split(separator: "\n") {
                let id = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty, id.contains("/"), !id.contains(" "), !seen.contains(id) else { continue }
                seen.insert(id)

                let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
                let provider = parts[0]
                let modelSlug = parts.count > 1 ? parts[1] : id
                let opt = ModelOption(id: id, displayName: "\(modelSlug) (\(provider))", group: provider)

                // Prioritize user-authenticated providers (e.g. deepseek/*, anthropic/*) above built-in free pool
                if provider.lowercased() == "opencode" {
                    builtinOptions.append(opt)
                } else {
                    primaryOptions.append(opt)
                }
            }
        }

        let combined = primaryOptions + builtinOptions
        return DriverModelCatalog(
            options: combined,
            defaultModelId: defaultModel ?? primaryOptions.first?.id ?? builtinOptions.first?.id,
            lastUpdated: Date(),
            isLoading: false
        )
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
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = EnvironmentResolver.shared.resolvedEnvironment()

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                process.terminate()
                return nil
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
