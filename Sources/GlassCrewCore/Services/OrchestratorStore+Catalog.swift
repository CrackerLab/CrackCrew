import Foundation

extension OrchestratorStore {
    // MARK: - Live Model Catalog Discovery & 1-Click Model Switching

    public func refreshModelCatalogsInBackground(forceRefresh: Bool = false) {
        let drivers: [DriverType] = [.codexCLI, .opencodeCLI, .agyCLI, .openAIAPI]
        let overrides = Dictionary(uniqueKeysWithValues: drivers.map { driver in
            let overridePath = agents.first(where: { $0.driver == driver && !$0.binaryPath.isEmpty })?.binaryPath ?? ""
            return (driver, overridePath)
        })
        refreshModelCatalogs(overrides, forceRefresh: forceRefresh)
    }

    public func refreshModelCatalog(for driver: DriverType, binaryOverride: String = "", forceRefresh: Bool = false) {
        refreshModelCatalogs([driver: binaryOverride], forceRefresh: forceRefresh)
    }

    private func refreshModelCatalogs(_ overrides: [DriverType: String], forceRefresh: Bool) {
        let service = ModelCatalogService.shared
        let request = UUID()
        var loading = modelCatalogs
        for driver in overrides.keys {
            modelCatalogRequests[driver] = request
            var catalog = loading[driver] ?? service.cachedCatalog(for: driver)
            catalog.isLoading = true
            loading[driver] = catalog
        }
        if modelCatalogs != loading { modelCatalogs = loading }

        for (driver, override) in overrides {
            Task { [weak self] in
                let catalog = await service.fetchCatalog(for: driver, binaryOverride: override, forceRefresh: forceRefresh)
                self?.stageModelCatalog(catalog, for: driver, request: request)
            }
        }
    }

    private func stageModelCatalog(_ catalog: DriverModelCatalog, for driver: DriverType, request: UUID) {
        guard modelCatalogRequests[driver] == request else { return }
        let needsPublication = pendingModelCatalogs.isEmpty
        pendingModelCatalogs[driver] = (request, catalog)
        guard needsPublication else { return }
        // Coalesce quick completions without hiding them while an unrelated CLI is slow.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            self?.publishModelCatalogs()
        }
    }

    private func publishModelCatalogs() {
        let current = pendingModelCatalogs.filter { modelCatalogRequests[$0.key] == $0.value.request }
        pendingModelCatalogs.removeAll(keepingCapacity: true)
        for driver in current.keys { modelCatalogRequests.removeValue(forKey: driver) }
        let updated = modelCatalogs.merging(current.mapValues(\.catalog)) { _, latest in latest }
        if modelCatalogs != updated { modelCatalogs = updated }
        if let openCode = current[.opencodeCLI]?.catalog {
            syncDynamicOpenCodeFreeAgents(from: openCode)
        }
    }

    /// Dynamically aligns built-in free members with live `opencode models` output (zero backend server needed!).
    func syncDynamicOpenCodeFreeAgents(from catalog: DriverModelCatalog) {
        guard canModifyData else { return }
        let liveFreeOptions = catalog.options.filter { $0.id.lowercased().hasPrefix("opencode/") }
        guard !liveFreeOptions.isEmpty else { return }

        let liveIds = Set(liveFreeOptions.map(\.id))
        var changed = false
        var retired: [AgentConfig] = []

        // 1. Auto-enable live built-in free models; disable retired ones that OpenCode removed
        for idx in agents.indices where agents[idx].isFreeBuiltin == true {
            let shouldBeEnabled = liveIds.contains(agents[idx].modelId) && agents[idx].userDisabled != true
            if agents[idx].isEnabled != shouldBeEnabled {
                agents[idx].isEnabled = shouldBeEnabled
                if !shouldBeEnabled {
                    retired.append(agents[idx])
                }
                changed = true
            }
        }

        // 2. Auto-add any newly launched OpenCode free models
        let accents: [AgentAccent] = [.indigo, .cyan, .emerald, .amber, .purple, .rose]
        for (offset, opt) in liveFreeOptions.enumerated() {
            if agents.contains(where: { $0.driver == .opencodeCLI && $0.modelId == opt.id }) {
                continue
            }
            let slug = opt.id.split(separator: "/", maxSplits: 1).last.map(String.init) ?? opt.id
            let cleanSlug = slug
                .replacingOccurrences(of: "-free", with: "", options: .caseInsensitive)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
            let prettyName = cleanSlug
                .split(separator: "-")
                .map { token -> String in
                    let s = String(token)
                    return s.count <= 3 ? s.uppercased() : s.prefix(1).uppercased() + s.dropFirst()
                }
                .joined(separator: " ") + " Free"
            let rawHandle = cleanSlug
                .lowercased()
                .replacingOccurrences(of: "[^a-z0-9]", with: "", options: .regularExpression)
            var handle = rawHandle.isEmpty ? "free\(offset + 1)" : String(rawHandle.prefix(14))
            if agents.contains(where: { $0.handle.lowercased() == handle }) {
                handle += "free"
            }

            let newAgent = AgentConfig(
                id: "free-\(slug.lowercased())",
                name: prettyName,
                handle: handle,
                roleSummary: "OpenCode 实时同步免费模型 · 零费用",
                driver: .opencodeCLI,
                binaryPath: "",
                modelId: opt.id,
                reasoningEffort: nil,
                apiBaseURL: "",
                apiKey: "",
                customCommandTemplate: "",
                accent: accents[offset % accents.count],
                canBeOrchestrator: false,
                isEnabled: true,
                isFreeBuiltin: true
            )
            agents.append(newAgent)
            changed = true
        }

        if changed {
            for agent in retired {
                replaceUnavailableRoomOrchestrator(agent.id)
                stopWatchdogsInvolving(agentId: agent.id, reason: "免费模型成员「\(agent.name)」已不可用，已停止关联的定时监工。")
            }
            pinUnassignedRoomOrchestrators()
            persistImmediatelyAsync()
        }
    }

    public func modelOptions(for driver: DriverType) -> [ModelOption] {
        if let cat = modelCatalogs[driver], !cat.options.isEmpty {
            return cat.options
        }
        return ModelCatalogService.shared.cachedCatalog(for: driver).options
    }

    /// Agent-scoped safe model options (strictly isolates OpenCode/API members to their own vendor/provider).
    public func modelOptions(for agent: AgentConfig, allowAllIfUnscoped: Bool = false) -> [ModelOption] {
        let all = modelOptions(for: agent.driver)
        return ModelCatalogService.shared.filteredModelOptions(
            for: agent,
            from: all,
            allowAllIfUnscoped: allowAllIfUnscoped
        )
    }

    public func defaultModelId(for driver: DriverType) -> String? {
        if let def = modelCatalogs[driver]?.defaultModelId, !def.isEmpty {
            return def
        }
        return ModelCatalogService.shared.cachedCatalog(for: driver).defaultModelId
            ?? (driver == .codexCLI ? ModelCatalogService.shared.readCodexDefaultModelFromConfig() : nil)
    }

    public func defaultModelId(for agent: AgentConfig) -> String? {
        if agent.driver == .opencodeCLI {
            let scoped = modelOptions(for: agent)
            if let def = defaultModelId(for: .opencodeCLI), scoped.contains(where: { $0.id == def }) {
                return def
            }
            return scoped.first?.id
        }
        return defaultModelId(for: agent.driver)
    }

    /// Human-readable active model info for an agent (distinguishing explicit selection vs inherited CLI default).
    public func effectiveModelDisplay(for agent: AgentConfig) -> (shortLabel: String, rawId: String, isDefault: Bool) {
        let explicit = agent.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            let friendly = friendlyModelLabel(for: explicit, driver: agent.driver)
            return (friendly, explicit, false)
        }
        if let def = defaultModelId(for: agent), !def.isEmpty {
            let friendly = friendlyModelLabel(for: def, driver: agent.driver)
            return ("\(friendly) (默认)", def, true)
        }
        return ("CLI 默认", "", true)
    }

    public func friendlyModelLabel(for rawId: String, driver: DriverType? = nil) -> String {
        let trimmed = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "CLI 默认" }
        if let driver, let match = modelOptions(for: driver).first(where: { $0.id == trimmed }) {
            return match.displayName
        }
        return ModelCatalogService.shared.friendlyLabel(for: trimmed, driver: driver)
    }

    /// Switches an agent's active model on the fly and clears stale CLI sessions so the next message runs on the new model.
    public func switchAgentModel(agentId: String, to newModelId: String) {
        guard canModifyData else { return }
        guard let idx = agents.firstIndex(where: { $0.id == agentId }) else { return }
        let cleaned = newModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard agents[idx].modelId != cleaned else { return }

        configurationRevisions[agentId, default: 0] += 1
        agents[idx].modelId = cleaned
        for rIdx in rooms.indices {
            rooms[rIdx].agentSessions.removeValue(forKey: agentId)
        }
        clearWorkspaceDedupCache(forAgentId: agentId)

        let updatedAgent = agents[idx]
        let display = effectiveModelDisplay(for: updatedAgent)
        persistImmediatelyAsync()
        showToast("已将 \(updatedAgent.name) 切至 \(display.shortLabel)，下一轮生效")
    }

    public func supportedReasoningEfforts(for driver: DriverType, modelId: String) -> [String] {
        if driver == .codexCLI, let cat = modelCatalogs[.codexCLI] {
            let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
            let target = trimmed.isEmpty ? (cat.defaultModelId ?? "") : trimmed
            if let opt = cat.options.first(where: { $0.id == target }),
               let levels = opt.supportedEfforts, !levels.isEmpty {
                return levels
            }
        }
        return ModelCatalogService.shared.supportedReasoningEfforts(for: driver, modelId: modelId)
    }

    public func effectiveReasoningEffortDisplay(for agent: AgentConfig) -> (shortLabel: String, rawLevel: String, isDefault: Bool) {
        let explicit = (agent.reasoningEffort ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            return (ModelCatalogService.effortShortBadge(explicit), explicit, false)
        }
        let detected = ModelCatalogService.shared.effectiveReasoningEffort(for: agent)
        if !detected.level.isEmpty {
            return ("\(ModelCatalogService.effortShortBadge(detected.level)) (默认)", detected.level, true)
        }
        return ("默认深度", "", true)
    }

    public func switchAgentReasoningEffort(agentId: String, to newEffort: String) {
        guard canModifyData else { return }
        guard let idx = agents.firstIndex(where: { $0.id == agentId }) else { return }
        let cleaned = newEffort.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = (agents[idx].reasoningEffort ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard current != cleaned else { return }

        configurationRevisions[agentId, default: 0] += 1
        agents[idx].reasoningEffort = cleaned.isEmpty ? nil : cleaned
        for rIdx in rooms.indices {
            rooms[rIdx].agentSessions.removeValue(forKey: agentId)
        }
        clearWorkspaceDedupCache(forAgentId: agentId)

        let updatedAgent = agents[idx]
        let display = effectiveReasoningEffortDisplay(for: updatedAgent)
        persistImmediatelyAsync()
        showToast("已将 \(updatedAgent.name) 思考深度切至 \(display.shortLabel)，下一轮生效")
    }
}
