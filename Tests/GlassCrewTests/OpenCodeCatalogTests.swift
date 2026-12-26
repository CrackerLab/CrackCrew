import Foundation
import Testing
@testable import GlassCrewCore

@Suite(.serialized)
struct OpenCodeCatalogTests {
    private func catalog(_ ids: [String]) -> DriverModelCatalog {
        DriverModelCatalog(options: ids.map { .init(id: $0, displayName: $0, group: String($0.prefix { $0 != "/" })) })
    }

    private func legacyAgent() -> AgentConfig {
        var agent = AgentConfig.builtInFreeRoster()[0]
        agent.id = "free-sample-pro"
        agent.name = "Sample PRO Free"
        agent.handle = "samplepro"
        agent.modelId = "opencode/sample-pro"
        agent.roleSummary = "OpenCode 实时同步免费模型 · 零费用"
        agent.isEnabled = true
        return agent
    }

    @MainActor private func withStore(_ body: @MainActor (OrchestratorStore) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OrchestratorStore(workspace: WorkspaceManager(rootOverride: root), skipAutomaticDiscovery: true)
        try await wait { !store.isLoadingData }
        try await body(store)
        await store.prepareToQuit()
        try await wait { !store.isGalaxyRefreshing }
    }

    @MainActor private func wait(_ ready: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(20))
        while !ready(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        try #require(ready())
    }

    @Test func freeBadgeUsesProviderAndModelInsteadOfLocalNameOrFlag() {
        var item = legacyAgent()
        #expect(!item.isFreePoolAgent)
        item.isFreeBuiltin = nil
        #expect(!item.isFreePoolAgent)
        item.id = "collaborator"
        #expect(!item.isFreePoolAgent)
        item.modelId = "opencode/mimo-v2.6-flash-free"
        #expect(item.isFreePoolAgent)
        item.modelId = "opencode/big-pickle"
        #expect(item.isFreePoolAgent)
        for id in ["opencode/foo-free-pro", "other/pro-free", "opencode/", "opencode/x/y-free",
                   "opencode/abc free-free", "opencode/-free", "opencode/free", ""] {
            item.modelId = id
            #expect(!item.isFreePoolAgent, "Wrong badge for \(id)")
        }
        item.modelId = "opencode/foo-free"
        item.driver = .customCLI
        item.isFreeBuiltin = true
        #expect(!item.isFreePoolAgent)
        #expect(AgentConfig.builtInFreeRoster().allSatisfy { $0.isFreePoolAgent })
    }

    @Test @MainActor func mixedCatalogDoesNotEnrollRegularModels() async throws {
        try await withStore { store in
            let before = store.defaultCrewIds
            let previous = store.currentRoomMembers.map(\.id)
            let data = catalog(["opencode/mimo-v2.6-flash-free", "opencode/sample-pro", "opencode/sample-free",
                                "third/sample-free", "opencode/sample-free-latest", "opencode/sample-free",
                                "opencode/big-pickle"])
            store.syncDynamicOpenCodeFreeAgents(from: data)
            store.syncDynamicOpenCodeFreeAgents(from: data)
            #expect(!store.agents.contains { $0.modelId == "opencode/sample-pro" })
            #expect(!store.agents.contains { $0.modelId == "opencode/sample-free-latest" })
            #expect(!store.agents.contains { $0.modelId == "third/sample-free" })
            #expect(store.agents.filter { $0.modelId == "opencode/sample-free" }.count == 1)
            #expect(store.agents.contains { $0.modelId == "opencode/mimo-v2.6-flash-free" && $0.isEnabled })
            #expect(store.defaultCrewIds == before)
            #expect(store.currentRoomMembers.map(\.id) == previous)
        }
    }

    @Test @MainActor func paidOnlyAndMissingOutputsHaveDifferentMeaning() async throws {
        try await withStore { store in
            let id = "opencode/offline-fixture-free"
            store.syncDynamicOpenCodeFreeAgents(from: catalog([id]))
            let enabled = store.agents
            store.syncDynamicOpenCodeFreeAgents(from: catalog([]))
            store.syncDynamicOpenCodeFreeAgents(from: catalog(["another/foo"]))
            #expect(store.agents == enabled)
            store.syncDynamicOpenCodeFreeAgents(from: catalog(["opencode/sample-pro"]))
            #expect(!store.agents.contains { $0.modelId == "opencode/sample-pro" })
            #expect(!store.agents.contains { $0.isEnabled && $0.isFreeBuiltin == true })
            store.syncDynamicOpenCodeFreeAgents(from: catalog([id]))
            #expect(store.agents.contains { $0.isEnabled && $0.modelId == id })
        }
    }

    @Test @MainActor func multipleSimilarSlugsRemainIndividuallyAddressable() async throws {
        try await withStore { store in
            let ids = (1...5).map { "opencode/overlapping-slug-name-\($0)-free" }
            store.syncDynamicOpenCodeFreeAgents(from: catalog(ids))
            let entries = store.agents.filter { ids.contains($0.modelId) }
            #expect(entries.count == ids.count)
            #expect(Set(entries.map(\.handle)).count == ids.count)
            for agent in entries {
                let routed = MessageSyntax.route("@\(agent.handle) 继续", candidates: store.agents, broadcast: [])
                #expect(routed.agents.map(\.id) == [agent.id])
            }
        }
    }

    @Test @MainActor func existingCustomMemberRemainsIndependent() async throws {
        try await withStore { store in
            var custom = legacyAgent()
            custom.id = "user"
            custom.name = "My reviewer"
            custom.isFreeBuiltin = nil
            store.saveAgent(custom)
            store.syncDynamicOpenCodeFreeAgents(from: catalog(["opencode/sample-pro","opencode/other-free"]))
            let actual = try #require(store.agents.first { $0.id == custom.id })
            #expect(!actual.isFreePoolAgent)
            #expect(actual.isEnabled && actual.modelId == custom.modelId && actual.name == custom.name)
            #expect(store.agents.filter { $0.modelId == custom.modelId }.count == 1)
        }
    }

    @Test @MainActor func explicitFreeMemberCannotBeSwitchedToUnspecifiedOrPaidByQuickAction() async throws {
        try await withStore { store in
            let initial = try #require(store.agents.first { $0.isFreeBuiltin == true })
            for newID in ["", "opencode/sample-pro", "other/sample-free"] {
                store.switchAgentModel(agentId: initial.id, to: newID)
                #expect(store.agents.first { $0.id == initial.id } == initial)
            }
        }
    }

    @Test func parserSkipsNoiseAndPreservesManualProviderChoices() {
        let raw = """
        /
        ///
        opencode/
        /opencode/invalid-free
        opencode//broken-free
        opencode/synthetic-free
        opencode/synthetic-free
        opencode/synthetic-paid
        opencode/not valid-free
        opencode/a\tb
        https://example.invalid/test
        operator/nested/choice
        elsewhere/choice:variant
        """
        let ids = ModelCatalogService.openCodeOptions(from: raw).map(\.id)
        #expect(ids == ["operator/nested/choice", "elsewhere/choice:variant",
                        "opencode/synthetic-free", "opencode/synthetic-paid"])
        let selected = ids.filter(AgentConfig.isOpenCodeFreeModel)
        #expect(selected == ["opencode/synthetic-free"])
    }

    @Test @MainActor func legacyMisclassificationIsPausedBeforeRestoringWatchdog() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = WorkspaceManager(rootOverride: root)
        let original = OrchestratorStore(workspace: workspace, skipAutomaticDiscovery: true)
        try await wait { !original.isLoadingData }
        let old = legacyAgent()
        let leader = try #require(original.currentRoomMembers.first)
        let room = try #require(original.currentRoom)
        original.agents.append(old)
        original.addMember(old.id, to: room.id)
        let index = try #require(original.currentRoomIndex)
        original.rooms[index].orchestratorId = old.id
        let saved = ChatMessage(senderType: .agent, agentId: old.id, senderName: old.name, content: "sample")
        original.rooms[index].messages.append(saved)
        original.startWatchdog(roomId: room.id, targetAgentId: old.id, supervisorAgentId: leader.id,
                               intervalMinutes: 60, maxRestarts: 3, goal: "sample")
        #expect(original.currentRoom?.watchdog?.isEnabled == true)
        await original.prepareToQuit()
        try await wait { !original.isGalaxyRefreshing }
        let reopened = OrchestratorStore(workspace: workspace, skipAutomaticDiscovery: true)
        try await wait { !reopened.isLoadingData }
        var item = try #require(reopened.agents.first { $0.id == old.id })
        #expect(!item.isEnabled && !item.isFreePoolAgent && item.needsOpenCodeReview)
        #expect(!item.roleSummary.contains("零费用") && item.name == "Sample PRO")
        #expect(item.handle == old.handle && item.modelId == old.modelId)
        #expect(reopened.currentRoom?.messages.contains { $0.id == saved.id && $0.content == saved.content && $0.senderName == saved.senderName } == true)
        #expect(reopened.currentRoom?.memberIds?.contains(old.id) == true)
        #expect(!reopened.currentRoomMembers.contains { $0.id == old.id })
        #expect(reopened.activeOrchestrator?.id != old.id)
        #expect(reopened.currentRoom?.watchdog?.isEnabled == false)
        reopened.syncDynamicOpenCodeFreeAgents(from: catalog([old.modelId, "opencode/example-free"]))
        #expect(!reopened.currentRoomMembers.contains { $0.id == old.id })
        #expect(reopened.runningJobs.isEmpty)
        item.isEnabled = true
        reopened.saveAgent(item)
        let manual = try #require(reopened.agents.first { $0.id == item.id })
        #expect(manual.isEnabled && !manual.needsOpenCodeReview && manual.isFreeBuiltin == nil)
        #expect(manual.modelId == old.modelId && !manual.isFreePoolAgent)
        reopened.syncDynamicOpenCodeFreeAgents(from: catalog(["opencode/example-free"]))
        #expect(reopened.currentRoomMembers.contains { $0.id == manual.id })
        #expect(reopened.currentRoom?.watchdog?.isEnabled == false)
        await reopened.prepareToQuit()
        try await wait { !reopened.isGalaxyRefreshing }
        let verified = OrchestratorStore(workspace: workspace, skipAutomaticDiscovery: true)
        try await wait { !verified.isLoadingData }
        #expect(verified.agents.first { $0.id == old.id } == manual)
        await verified.prepareToQuit()
        try await wait { !verified.isGalaxyRefreshing }
    }

    @Test func unmanagedUserTextIsNeverRewrittenByCatalogMigration() {
        var item = legacyAgent()
        item.name = "My reviewer Free"
        item.roleSummary = "my label"
        item.reconcileLegacyFreeMember()
        #expect(item.name == "My reviewer Free" && item.roleSummary == "my label")
        #expect(!item.isEnabled && item.needsOpenCodeReview)
        let once = item
        item.reconcileLegacyFreeMember()
        #expect(once == item)
        var external = legacyAgent()
        external.driver = .customCLI
        external.name = "A custom integration"
        external.roleSummary = "specific"
        external.reconcileLegacyFreeMember()
        #expect(!external.isFreePoolAgent && external.isFreeBuiltin == nil && external.isEnabled)
        #expect(external.name == "A custom integration" && external.roleSummary == "specific")
    }

    @Test @MainActor func reservedHandlesAndExistingIdsCannotCauseEntityCollisions() async throws {
        try await withStore { store in
            var existing = legacyAgent()
            existing.id = "free-occupied-free"
            existing.isFreeBuiltin = nil
            existing.handle = "occupied"
            existing.name = "Do not replace"
            store.saveAgent(existing)
            let ids = ["opencode/occupied-free","opencode/all-free","opencode/occupied-2-free"]
            store.syncDynamicOpenCodeFreeAgents(from: catalog(ids))
            store.syncDynamicOpenCodeFreeAgents(from: catalog(ids.reversed()))
            let allIDs = store.agents.map(\.id)
            #expect(allIDs.count == Set(allIDs).count)
            #expect(store.agents.first { $0.id == existing.id }?.name == "Do not replace")
            let items = store.agents.filter { ids.contains($0.modelId) }
            #expect(items.count == ids.count)
            for item in items {
                #expect(item.handle != "all" && item.handle != "occupied")
                let routed = MessageSyntax.route("@\(item.handle) hello", candidates: store.agents, broadcast: store.agents)
                #expect(routed.agents.map(\.id) == [item.id])
            }
        }
    }

    @Test func unverifiedBuiltinCannotRunWithThePaidDefault() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("fixture")
        try Data("#!/bin/sh\nprintf 'unexpected launch'\nexit 2\n".utf8).write(to: bin)
        try FileManager.default.setAttributes([.posixPermissions:0o700], ofItemAtPath: bin.path)
        for model in ["", "opencode/not-free-pro", "other/sample-free"] {
            var agent = legacyAgent()
            agent.binaryPath = bin.path
            agent.modelId = model
            let result = await CLIRunner().run(agent: agent, prompt: "synthetic", workingDirectory: root, sessionId: nil,
                                               readOnly: true, permissionMode: .safe, handle: .init(agentId: agent.id, roomId: UUID()),
                                               onStreamDelta: { _ in }, onActivity: { _ in })
            #expect(result.errorMessage?.hasPrefix("未发送。") == true)
            #expect(result.errorMessage?.contains("计费") == true)
        }
    }

    @Test @MainActor func catalogOrderIsNotAConfiguredDefault() async throws {
        try await withStore { store in
            var agent = legacyAgent()
            agent.id = "my-reviewer"
            agent.isFreeBuiltin = nil
            agent.modelId = ""
            agent.name = "OpenCode"
            var options = catalog(["opencode/sample-free", "opencode/sample-pro", "other/safe-sample"])
            store.modelCatalogs[.opencodeCLI] = options
            let missing = store.defaultModelId(for: agent)
            let label = store.effectiveModelDisplay(for: agent).rawId
            #expect(missing == nil)
            #expect(label.isEmpty)
            options.defaultModelId = "other/safe-sample"
            store.modelCatalogs[.opencodeCLI] = options
            let configured = store.defaultModelId(for: agent)
            let inherited = store.effectiveModelDisplay(for: agent).rawId
            let choices = store.modelOptions(for: agent).map(\.id)
            #expect(configured == options.defaultModelId)
            #expect(inherited == options.defaultModelId)
            #expect(choices == ["opencode/sample-free", "opencode/sample-pro"])
            agent.modelId = "opencode/sample-free"
            let explicit = store.effectiveModelDisplay(for: agent).rawId
            #expect(explicit == agent.modelId)
        }
    }

    @Test @MainActor func deliberateEditLeavesTheAutomaticPoolWithoutChangingOtherMembers() async throws {
        try await withStore { store in
            let id = "free-mimo-26"
            let selected = store.agents.first { $0.id == id }
            var manual = try #require(selected)
            let unaffected = store.agents.filter { $0.id != id }
            manual.modelId = "opencode/sample-pro"
            store.saveAgent(manual)
            let saved = store.agents.first { $0.id == id }
            let actual = try #require(saved)
            #expect(actual.isEnabled && actual.isFreeBuiltin == nil && !actual.isFreePoolAgent)
            #expect(!actual.name.contains(" Free") && !actual.roleSummary.contains("免费"))
            let otherAgents = store.agents.filter { $0.id != id }
            #expect(otherAgents == unaffected)
            store.syncDynamicOpenCodeFreeAgents(from: catalog(["opencode/sample-pro", "opencode/mimo-v2.6-flash-free"]))
            let current = store.agents.first { $0.id == id }
            let alternatives = store.agents.filter { $0.modelId == "opencode/mimo-v2.6-flash-free" && $0.isFreePoolAgent }
            #expect(current == actual)
            #expect(alternatives.count == 1)
        }
    }
}
