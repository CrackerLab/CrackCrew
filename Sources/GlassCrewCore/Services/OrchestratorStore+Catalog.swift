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

        let codexPaths = agents.compactMap { $0.driver == .codexCLI ? $0.binaryPath : nil }
        for (driver, override) in overrides {
            Task { [weak self] in
                let catalog = await service.fetchCatalog(for: driver, binaryOverride: override,
                                                         forceRefresh: forceRefresh, codexPaths: codexPaths)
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
        // No output, errors or other providers alone cannot retire the whole pool.
        // A valid OpenCode catalog containing only ordinary models can.
        guard catalog.options.contains(where: { $0.id.hasPrefix("opencode/") && $0.id.count > 9 }) else { return }
        let liveFreeOptions = catalog.options.filter { AgentConfig.isOpenCodeFreeModel($0.id) }

        let liveIds = Set(liveFreeOptions.map(\.id))
        var changed = false
        var retired: [AgentConfig] = []

        // 1. Auto-enable live built-in free models; disable retired ones that OpenCode removed
        for idx in agents.indices where agents[idx].isFreeBuiltin == true && agents[idx].driver == .opencodeCLI {
            let shouldBeEnabled = agents[idx].isFreePoolAgent && liveIds.contains(agents[idx].modelId) && agents[idx].userDisabled != true
            if agents[idx].isEnabled != shouldBeEnabled {
                configurationRevisions[agents[idx].id, default: 0] += 1
                agents[idx].isEnabled = shouldBeEnabled
                if !shouldBeEnabled {
                    retired.append(agents[idx])
                }
                changed = true
            }
        }

        // 2. Auto-add any newly launched OpenCode free models
        let accents: [AgentAccent] = [.indigo, .cyan, .emerald, .amber, .purple, .rose]
        var reserved = Set(agents.flatMap { [$0.handle.lowercased(), $0.id.lowercased(),
                                                $0.name.lowercased().replacingOccurrences(of: " ", with: "")] })
        reserved.insert("all")
        func unique(_ stem: String) -> String {
            var key = stem, i = 2
            while !reserved.insert(key).inserted { key = stem + String(i); i += 1 }
            return key
        }
        for (offset, opt) in liveFreeOptions.enumerated() {
            if agents.contains(where: { $0.driver == .opencodeCLI && $0.modelId == opt.id }) {
                continue
            }
            let slug = opt.id.split(separator: "/", maxSplits: 1).last.map(String.init) ?? opt.id
            let cleanSlug = (slug.hasSuffix("-free") ? String(slug.dropLast(5)) : slug)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
            let prettyName = AgentConfig.freeDisplayName(cleanSlug)
            let rawHandle = cleanSlug.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            let id = unique("free-\(slug.lowercased())")
            reserved.insert(prettyName.lowercased().replacingOccurrences(of: " ", with: ""))
            let handle = unique(rawHandle.isEmpty ? "free\(offset + 1)" : String(rawHandle.prefix(14)))
            let newAgent = AgentConfig(
                id: id,
                name: prettyName,
                handle: handle,
                roleSummary: AgentConfig.catalogRole,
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

    public func codexReadiness(for agent: AgentConfig) -> CodexReadiness? {
        guard agent.driver == .codexCLI, let catalog = modelCatalogs[.codexCLI],
              let runtime = catalog.codexInventory else { return nil }
        return runtime.readiness(for: agent, choices: catalog.options)
    }

    /// Recognize the user's last failed turn, including messages written by 0.8.2.
    /// Model selection and draft retrieval are separate from sending a request.
    public var latestCodexRejection: CodexRejection? {
        guard let room = currentRoom, let reply = room.messages.last,
              reply.isError, reply.senderType == .agent, reply.wasStopped != true,
              let id = reply.agentId,
              let agent = members(in: room).first(where: { $0.id == id && $0.driver == .codexCLI }),
              !isRoomBusy(room.id) else { return nil }
        let localFailure = reply.content.hasPrefix("未发送。") && reply.content.contains("Codex CLI")
        guard let rejected = CodexRejection.model(in: reply.content) ?? (localFailure ? "" : nil) else { return nil }
        let status = codexReadiness(for: agent)
        let model = rejected.isEmpty ? (reply.resolvedModel ?? "") : rejected
        let canRestore = recoverableCodexQuestion(in: room, reply: reply, agent: agent) != nil
        var alternatives: [ModelOption] = []
        if let catalog = modelCatalogs[.codexCLI], let runtime = catalog.codexInventory {
            alternatives = catalog.options.filter { choice in
                guard !choice.id.isEmpty, choice.id != model, choice.id != status?.model else { return false }
                var other = agent
                other.modelId = choice.id
                return runtime.readiness(for: other).issue == nil
            }
        }
        return CodexRejection(id: reply.id, roomID: room.id, agentID: id, handle: agent.handle,
                              rejectedModel: model, current: status, alternatives: alternatives,
                              canRestore: canRestore)
    }

    private func recoverableCodexQuestion(in room: TaskRoom, reply: ChatMessage, agent: AgentConfig) -> String? {
        guard let requestID = reply.sourceUserMessageID,
              let source = room.messages.dropLast().last,
              source.id == requestID, source.senderType == .user, source.decisionReplyTo == nil,
              source.awaitingDispatch != true, let receipts = source.deliveries, receipts.count == 1,
              let receipt = receipts.first, receipt.agentID == agent.id, receipt.handle == agent.handle,
              receipt.phase == .failed || receipt.phase == .unsent,
              !source.content.isEmpty, !MessageSyntax.requestsBroadcast(source.content) else { return nil }
        return source.content
    }

    public func questionToRestore(_ expected: CodexRejection) -> String? {
        guard canModifyData, currentRoom?.id == expected.roomID, latestCodexRejection == expected,
              let room = currentRoom, let reply = room.messages.last,
              let agent = members(in: room).first(where: { $0.id == expected.agentID }) else { return nil }
        return recoverableCodexQuestion(in: room, reply: reply, agent: agent)
    }

    public func chooseCodexAlternative(_ model: String, after expected: CodexRejection) {
        guard latestCodexRejection == expected, expected.alternatives.contains(where: { $0.id == model }) else { return }
        switchAgentModel(agentId: expected.agentID, to: model)
    }

    public var isCheckingCodex: Bool { modelCatalogs[.codexCLI]?.isLoading == true }

    public func modelMenuLabel(_ option: ModelOption, for agent: AgentConfig) -> String {
        guard agent.driver == .codexCLI, let inventory = modelCatalogs[.codexCLI]?.codexInventory,
              !inventory.customProvider, let minimum = CodexVersion.minimum(for: option.id) else { return option.displayName }
        var candidate = agent
        candidate.modelId = option.id
        let status = inventory.readiness(for: candidate)
        guard status.issue != nil, status.version != nil else { return option.displayName }
        return "\(option.displayName) · 需 CLI \(minimum)+"
    }

    public var blockedCodexMember: AgentConfig? {
        guard !codexBlockedTargets.isEmpty, let room = currentRoom, let id = codexBlockedTargets[room.id],
              let agent = members(in: room).first(where: { $0.id == id }),
              codexReadiness(for: agent)?.issue != nil else { return nil }
        return agent
    }

    public func dismissCodexWarning() {
        if let room = currentRoom { codexBlockedTargets.removeValue(forKey: room.id) }
    }

    public func recheckCodex(including path: String = "") {
        guard !isCheckingCodex else { return }
        refreshModelCatalog(for: .codexCLI, binaryOverride: path, forceRefresh: true)
    }

    public func useAutomaticCodex(for agent: AgentConfig) {
        guard canModifyData, agents.contains(agent), agent.driver == .codexCLI,
              codexReadiness(for: agent)?.canUseAutomatic == true else { return }
        var updated = agent
        updated.binaryPath = ""
        saveAgent(updated)
        showToast("已改用自动探测。请核对后再发送。")
    }

    func checkCodexRecipients(_ recipients: [AgentConfig], in roomID: UUID) -> Bool {
        for member in recipients where member.driver == .codexCLI {
            if let status = codexReadiness(for: member), status.issue != nil {
                codexBlockedTargets[roomID] = member.id
                return false
            }
        }
        if codexBlockedTargets[roomID] != nil { codexBlockedTargets.removeValue(forKey: roomID) }
        return true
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
    }

    public func defaultModelId(for agent: AgentConfig) -> String? {
        if agent.driver == .opencodeCLI, let catalog = modelCatalogs[.opencodeCLI] {
            return catalog.defaultModelId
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
        if agents[idx].driver == .opencodeCLI && agents[idx].isFreeBuiltin == true {
            showToast("请在成员编辑中核对模型和计费方式。")
            return
        }

        configurationRevisions[agentId, default: 0] += 1
        agents[idx].modelId = cleaned
        for rIdx in rooms.indices {
            rooms[rIdx].clearSession(for: agentId)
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
            rooms[rIdx].clearSession(for: agentId)
        }
        clearWorkspaceDedupCache(forAgentId: agentId)

        let updatedAgent = agents[idx]
        let display = effectiveReasoningEffortDisplay(for: updatedAgent)
        persistImmediatelyAsync()
        showToast("已将 \(updatedAgent.name) 思考深度切至 \(display.shortLabel)，下一轮生效")
    }
}
