import Foundation
import SwiftUI
import AppKit
import CryptoKit

@MainActor
final class OrchestratorStore: ObservableObject {
    @Published private(set) var isLoadingData = true
    @Published private(set) var storageReadOnlyError: String? = nil
    @Published private(set) var storageWriteError: String?
    @Published private(set) var usageWriteError: String?
    private var usageReadError: String?

    var canModifyData: Bool { storageReadOnlyError == nil && storageWriteError == nil && !isQuitting }
    @Published var agents: [AgentConfig] = []
    @Published var defaultCrewIds: [String] = []
    @Published var activeOrchestratorId: String = "neon"
    @Published var permissionMode: ExecutionPermissionMode = .auto
    @Published var maxAutoHops: Int = 3
    @Published var rooms: [TaskRoom] = [] {
        didSet {
            guard let cached = contextMetricsCache else { return }
            let oldRoom = oldValue.first(where: { $0.id == cached.id })
            let newRoom = rooms.first(where: { $0.id == cached.id })
            guard let oldRoom, let newRoom,
                  oldRoom.compressedUpToCount == newRoom.compressedUpToCount,
                  Self.hasSameMessages(oldRoom.messages, newRoom.messages) else {
                contextMetricsCache = nil
                return
            }
        }
    }
    @Published var galaxySnapshot: GalaxySnapshot = GalaxySnapshot(nodes: [], edges: [], clusters: [], indexedAt: .distantPast)
    @Published var selectedRoomId: UUID? {
        didSet {
            if selectedRoomId != oldValue {
                refreshCanUndoForCurrentRoom()
            }
        }
    }

    @Published private var runtimeByRoom: [UUID: [String: AgentRuntimeState]] = [:]
    var runtimeStates: [String: AgentRuntimeState] { selectedRoomId.flatMap { runtimeByRoom[$0] } ?? [:] }
    @Published var modelCatalogs: [DriverType: DriverModelCatalog] = [:]
    private var modelCatalogRequests: [DriverType: UUID] = [:]
    private var pendingModelCatalogs: [DriverType: (request: UUID, catalog: DriverModelCatalog)] = [:]
    @Published var usageEntries: [UsageLedgerEntry] = []
    struct CheckpointPreview: Equatable {
        let roomID: UUID
        let files: WorkspaceHistory.UndoPreview
    }
    private enum UndoState { case queued, applying }
    @Published private var checkpointPreview: CheckpointPreview?
    @Published private(set) var isLoadingCheckpointPreview = false
    @Published private var undoStates: [UUID: UndoState] = [:]
    private var isSavingCheckpoint = false
    var currentCheckpointPreview: CheckpointPreview? {
        checkpointPreview?.roomID == currentRoom?.id ? checkpointPreview : nil
    }
    var canUndoCurrentRoom: Bool { currentCheckpointPreview != nil }
    var isUndoingInCurrentRoom: Bool {
        currentRoom.map { undoStates[$0.id] != nil } ?? false
    }
    @Published private var reviewsByRoom: [UUID: ActiveReviewState] = [:]
    @Published private var compressingRoomIDs: Set<UUID> = []
    var isCompressingContext: Bool { selectedRoomId.map(compressingRoomIDs.contains) ?? false }
    @Published private var watchdogProposals: [UUID: PendingWatchdogProposal] = [:]
    var pendingWatchdogProposal: PendingWatchdogProposal? {
        selectedRoomId.flatMap { watchdogProposals[$0] }
    }
    @Published var toastMessage: String?

    private let workspace = WorkspaceManager.shared
    private let runner = CLIRunner.shared
    private let watchdog = WatchdogService()
    private var activeHandles: [String: ActiveRunHandle] = [:] // key = "\(roomId)-\(agentId)"
    private var deliveredContext: [ConversationKey: DeliveredContext] = [:]
    @Published private var occupiedRooms: Set<UUID> = []
    private var roomJobs: [RoomJob] = []
    private var runningJobs: [UUID: RoomJob] = [:]
    private var watchdogChecks: [UUID: ActiveRunHandle] = [:]
    private var automaticTitles: [UUID: ActiveRunHandle] = [:]
    private var workspaceMonitor: WorkspaceChangeMonitor?
    private var configurationRevisions: [String: Int] = [:]
    private var liveMessages: [UUID: LiveChatMessage] = [:]

    private final class RunChain {
        let maxHops: Int
        let userMessageID: UUID?
        let userMessageIndex: Int?
        let orchestratorID: String?
        var hops = 0
        var cancelled = false
        var visitedAgentIds: Set<String> = []

        init(maxHops: Int, userMessageID: UUID?, userMessageIndex: Int?, orchestratorID: String?) {
            self.maxHops = maxHops
            self.userMessageID = userMessageID
            self.userMessageIndex = userMessageIndex
            self.orchestratorID = orchestratorID
        }

        func locateUserMessage(in messages: [ChatMessage]) -> Int? {
            guard let userMessageID else { return nil }
            if let userMessageIndex, messages.indices.contains(userMessageIndex), messages[userMessageIndex].id == userMessageID {
                return userMessageIndex
            }
            return messages.lastIndex { $0.id == userMessageID }
        }
    }

    private struct ConversationKey: Hashable {
        let roomID: UUID
        let agentID: String
    }

    private struct PromptContext {
        let files: String
        let brief: String?
        let todo: String?
    }

    private struct DeliveredContext {
        let sessionID: String
        let responseID: UUID
        let values: PromptContext
    }

    private struct RoomJob {
        let roomId: UUID
        let chain: RunChain
        let canStop: Bool
        let run: @MainActor (RunChain) async -> Void
    }

    private func enqueueRoomJob(_ roomId: UUID, canStop: Bool = true, userMessageID: UUID? = nil,
                                _ work: @escaping @MainActor (RunChain) async -> Void) {
        guard canModifyData, let room = rooms.first(where: { $0.id == roomId }) else { return }
        let chain = RunChain(maxHops: maxAutoHops, userMessageID: userMessageID,
                             userMessageIndex: userMessageID.flatMap { id in room.messages.lastIndex { $0.id == id } },
                             orchestratorID: orchestrator(in: room)?.id)
        roomJobs.append(RoomJob(roomId: roomId, chain: chain, canStop: canStop, run: work))
        updateOccupiedRooms()
        scheduleRoomJobs()
    }

    private func scheduleRoomJobs() {
        guard canModifyData else { return }
        while runningJobs.count < 2,
              let index = roomJobs.firstIndex(where: { runningJobs[$0.roomId] == nil }) {
            let job = roomJobs.remove(at: index)
            runningJobs[job.roomId] = job
            Task {
                if !job.chain.cancelled { await job.run(job.chain) }
                runningJobs.removeValue(forKey: job.roomId)
                updateOccupiedRooms()
                scheduleRoomJobs()
            }
        }
    }

    private func updateOccupiedRooms() {
        let busy = Set(runningJobs.values.filter(\.canStop).map(\.roomId))
            .union(roomJobs.filter(\.canStop).map(\.roomId)).union(watchdogChecks.keys)
        if occupiedRooms != busy { occupiedRooms = busy }
    }

    private func setRuntime(_ value: AgentRuntimeState, agentId: String, roomId: UUID) {
        guard rooms.contains(where: { $0.id == roomId }), runtimeByRoom[roomId]?[agentId] != value else { return }
        runtimeByRoom[roomId, default: [:]][agentId] = value
    }

    func liveMessage(for id: UUID) -> LiveChatMessage? { liveMessages[id] }
    private var persistDebounceTask: Task<Void, Never>?
    private var undoCheckTask: Task<Void, Never>?
    private var isQuitting = false

    init() {
        EnvironmentResolver.shared.warmUpAsync()
        Task {
            let data = await workspace.loadStartupData()
            let undoRecoveryErrors = data.readOnlyReason == nil
                ? await workspace.recoverUndoTransactions(in: data.state?.rooms ?? []) : []
            storageReadOnlyError = data.readOnlyReason ?? (undoRecoveryErrors.isEmpty ? nil : undoRecoveryErrors.joined(separator: "\n"))
            usageReadError = data.errors.isEmpty ? nil : data.errors.joined(separator: "\n")
            usageWriteError = usageReadError
            loadOrBootstrap(data.state)
            usageEntries = data.usage
            isLoadingData = false
            if canModifyData && !data.usage.isEmpty && data.errors.isEmpty {
                workspace.saveUsageLedgerAsync(data.usage)
            }
            let startupErrors = data.errors + undoRecoveryErrors
            if !startupErrors.isEmpty { showToast(startupErrors.joined(separator: "\n")) }
            guard canModifyData else { return }
            restoreActiveWatchdogs()
            refreshCanUndoForCurrentRoom()
            refreshGalaxyIndexInBackground()
            workspaceMonitor = WorkspaceChangeMonitor(root: workspace.rootURL) { [weak self] paths, rescan in
                Task { @MainActor in self?.workspaceDidChange(paths, rescan: rescan) }
            }
            if ProcessInfo.processInfo.environment["CRACKCREW_SKIP_AUTOMATIC_DISCOVERY"] != "1" {
                refreshModelCatalogsInBackground()
            }
        }
    }

    var currentRoom: TaskRoom? {
        guard let id = selectedRoomId else { return rooms.first }
        return rooms.first(where: { $0.id == id })
    }

    var currentRoomIndex: Int? {
        guard let id = selectedRoomId else { return nil }
        return rooms.firstIndex(where: { $0.id == id })
    }

    var orchestratorCandidates: [AgentConfig] {
        let roomCrew = currentRoomMembers
        return roomCrew.isEmpty ? agents.filter(\.isEnabled) : roomCrew
    }

    var activeOrchestrator: AgentConfig? {
        orchestrator(in: currentRoom)
    }

    private func orchestrator(in room: TaskRoom?) -> AgentConfig? {
        let roomCrew = members(in: room)
        if let match = roomCrew.first(where: { $0.id == activeOrchestratorId }) {
            return match
        }
        return roomCrew.first ?? agents.first(where: \.isEnabled)
    }

    /// Returns the active AI members in the currently selected room (per-room group roster).
    var currentRoomMembers: [AgentConfig] {
        members(in: currentRoom)
    }

    func members(in room: TaskRoom?) -> [AgentConfig] {
        let enabled = agents.filter(\.isEnabled)
        guard let ids = room?.memberIds, !ids.isEmpty else {
            let primary = enabled.filter { !$0.isFreePoolAgent }
            return primary.isEmpty ? enabled : primary
        }
        let filtered = ids.compactMap { id in enabled.first(where: { $0.id == id }) }
        return filtered.isEmpty ? enabled.filter { !$0.isFreePoolAgent } : filtered
    }

    func nonMembers(in room: TaskRoom?) -> [AgentConfig] {
        let inRoomIds = Set(members(in: room).map(\.id))
        return agents.filter { $0.isEnabled && !inRoomIds.contains($0.id) }
    }

    func addMember(_ agentId: String, to roomId: UUID) {
        guard canModifyData else { return }
        guard let idx = rooms.firstIndex(where: { $0.id == roomId }),
              let agent = agents.first(where: { $0.id == agentId && $0.isEnabled }) else { return }
        var currentIds = members(in: rooms[idx]).map(\.id)
        guard !currentIds.contains(agentId) else { return }
        currentIds.append(agentId)
        rooms[idx].memberIds = currentIds
        rooms[idx].messages.append(ChatMessage(
            senderType: .system,
            agentId: nil,
            senderName: "群成员",
            content: "已邀请 \(agent.name)（@\(agent.handle)）加入本群"
        ))
        rooms[idx].updatedAt = Date()
        syncCurrentRoomRosterAsync(room: rooms[idx])
        persistImmediatelyAsync()
    }

    func removeMember(_ agentId: String, from roomId: UUID) {
        guard canModifyData else { return }
        guard let idx = rooms.firstIndex(where: { $0.id == roomId }),
              let agent = agents.first(where: { $0.id == agentId }) else { return }
        var currentIds = members(in: rooms[idx]).map(\.id)
        guard currentIds.count > 1 else {
            showToast("每个任务群至少保留一位成员")
            return
        }
        currentIds.removeAll(where: { $0 == agentId })
        rooms[idx].memberIds = currentIds
        if activeOrchestratorId == agentId, let fallback = currentIds.first {
            activeOrchestratorId = fallback
        }
        rooms[idx].messages.append(ChatMessage(
            senderType: .system,
            agentId: nil,
            senderName: "群成员",
            content: "已将 \(agent.name) 移出本群"
        ))
        rooms[idx].updatedAt = Date()
        syncCurrentRoomRosterAsync(room: rooms[idx])
        persistImmediatelyAsync()
    }

    func toggleDefaultCrewMember(_ agentId: String) {
        guard canModifyData else { return }
        if defaultCrewIds.contains(agentId) {
            guard defaultCrewIds.count > 1 else {
                showToast("默认班底至少保留一位 AI")
                return
            }
            defaultCrewIds.removeAll(where: { $0 == agentId })
        } else {
            defaultCrewIds.append(agentId)
        }
        persistImmediatelyAsync()
    }

    private func syncCurrentRoomRosterAsync(room: TaskRoom) {
        let roster = members(in: room)
        enqueueRoomJob(room.id, canStop: false) { [self] _ in
            let dir = await workspace.ensureRoomReady(for: room, agents: roster)
            await workspace.syncRoomInfrastructureAsync(at: dir, agents: roster)
        }
    }

    var anyAgentBusyInCurrentRoom: Bool {
        guard let room = currentRoom else { return false }
        return isRoomBusy(room.id)
    }

    func isRoomBusy(_ roomId: UUID) -> Bool {
        if occupiedRooms.contains(roomId) || compressingRoomIDs.contains(roomId) {
            return true
        }
        return runtimeByRoom[roomId]?.values.contains(where: \.isBusy) == true
    }

    /// Implicit review state scoped to the currently selected room (nil when idle).
    var currentRoomActiveReview: ActiveReviewState? {
        selectedRoomId.flatMap { reviewsByRoom[$0] }
    }

    private var contextMetricsCache: (id: UUID, metrics: RoomContextMetrics)?

    private static func hasSameMessages(_ earlier: [ChatMessage], _ current: [ChatMessage]) -> Bool {
        guard earlier.count == current.count else { return false }
        return earlier.withUnsafeBufferPointer { before in
            current.withUnsafeBufferPointer { after in before.baseAddress == after.baseAddress }
        }
    }

    var currentRoomContextMetrics: RoomContextMetrics {
        guard let room = currentRoom else {
            return RoomContextMetrics(estimatedTokens: 0, activeMessageCount: 0)
        }
        if let cached = contextMetricsCache, cached.id == room.id { return cached.metrics }
        let startIdx = max(0, min(room.compressedUpToCount ?? 0, room.messages.count))
        var estimated = 0
        var messageCount = 0
        for msg in room.messages[startIdx...] where msg.senderType != .system {
            estimated += Self.estimateTokens(in: msg.content)
            messageCount += 1
        }
        // Account for brief & workspace baseline if compressed previously
        if (room.compressedUpToCount ?? 0) > 0 {
            estimated += 650
        }
        let metrics = RoomContextMetrics(estimatedTokens: estimated, activeMessageCount: messageCount)
        contextMetricsCache = (room.id, metrics)
        return metrics
    }

    private static func estimateTokens(in text: String) -> Int {
        var cjkCount = 0
        var otherCount = 0
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x4E00 && scalar.value <= 0x9FFF {
                cjkCount += 1
            } else {
                otherCount += 1
            }
        }
        return Int(Double(cjkCount) * 1.15 + Double(otherCount) * 0.28)
    }

    // MARK: - Persistence & Bootstrap (Zero Synchronous Disk Writes on MainActor)

    private func loadOrBootstrap(_ saved: PersistedAppState?) {
        if let saved {
            self.agents = saved.agents.isEmpty ? AgentConfig.defaultRoster() : saved.agents
            // Idempotently merge all built-in zero-cost OpenCode free members into existing rosters (never touches defaultCrewIds)
            var mergedAnyFree = false
            for freeAgent in AgentConfig.builtInFreeRoster() {
                if !self.agents.contains(where: { $0.id == freeAgent.id || ($0.driver == .opencodeCLI && $0.modelId == freeAgent.modelId) }) {
                    self.agents.append(freeAgent)
                    mergedAnyFree = true
                }
            }
            let primaryEnabledIds = self.agents.filter { $0.isEnabled && !$0.isFreePoolAgent }.map(\.id)
            self.defaultCrewIds = (saved.defaultCrewIds?.isEmpty == false) ? saved.defaultCrewIds! : primaryEnabledIds
            self.activeOrchestratorId = saved.activeOrchestratorId
            self.permissionMode = saved.permissionMode ?? .auto
            self.maxAutoHops = max(1, saved.maxAutoHops)
            self.rooms = saved.rooms
            self.selectedRoomId = saved.selectedRoomId.flatMap { id in saved.rooms.contains(where: { $0.id == id }) ? id : nil }
                ?? saved.rooms.first?.id
            var interrupted = false
            for roomIndex in rooms.indices {
                for messageIndex in rooms[roomIndex].messages.indices where rooms[roomIndex].messages[messageIndex].isStreaming {
                    rooms[roomIndex].messages[messageIndex].isStreaming = false
                    rooms[roomIndex].messages[messageIndex].isError = true
                    rooms[roomIndex].messages[messageIndex].content += "\n\n上次运行中断，已保留收到的内容。"
                    interrupted = true
                }
            }
            if mergedAnyFree || interrupted {
                persistImmediatelyAsync()
            }
        } else {
            self.agents = AgentConfig.defaultRoster()
            self.defaultCrewIds = self.agents.filter { $0.isEnabled && !$0.isFreePoolAgent }.map(\.id)
            self.activeOrchestratorId = "neon"
            self.maxAutoHops = 3
        }

        if rooms.isEmpty && canModifyData {
            createNewRoom(title: "新任务")
        }
    }

    private func makePersistedSnapshot() -> PersistedAppState {
        var persistedRooms = rooms
        for (id, live) in liveMessages {
            guard let room = persistedRooms.firstIndex(where: { $0.id == live.roomId }),
                  let message = persistedRooms[room].messages.lastIndex(where: { $0.id == id }),
                  persistedRooms[room].messages[message].isStreaming else { continue }
            persistedRooms[room].messages[message] = live.message
        }
        return PersistedAppState(
            agents: agents,
            activeOrchestratorId: activeOrchestratorId,
            maxAutoHops: maxAutoHops,
            rooms: persistedRooms,
            selectedRoomId: selectedRoomId,
            defaultCrewIds: defaultCrewIds,
            permissionMode: permissionMode
        )
    }

    func selectPermissionMode(_ mode: ExecutionPermissionMode) {
        guard canModifyData else { return }
        guard permissionMode != mode else { return }
        permissionMode = mode
        scheduleDebouncedPersist(delayMs: 120)
        showToast("已切换权限档位：\(mode.shortTitle)（\(mode.badgeSubtitle)）")
    }

    /// Total tokens consumed today (for the quiet sidebar badge next to "用量统计").
    var todayTotalTokens: Int {
        let startOfDay = Calendar.current.startOfDay(for: Date())
        return usageEntries
            .filter { $0.timestamp >= startOfDay }
            .reduce(0) { $0 + $1.usage.effectiveTotalTokens }
    }

    func recordUsageEntry(
        roomId: UUID,
        roomTitle: String,
        agent: AgentConfig,
        resolvedModelId: String?,
        usage: TokenUsageSnapshot?,
        durationSeconds: Double,
        purpose: UsagePurpose = .conversation
    ) {
        let model = (resolvedModelId?.isEmpty == false)
            ? resolvedModelId!
            : effectiveModelDisplay(for: agent).rawId
        let entry = UsageLedgerEntry(
            roomId: roomId,
            roomTitle: roomTitle,
            agentId: agent.id,
            agentName: agent.name,
            driver: agent.driver,
            modelId: model.isEmpty ? agent.driver.shortBadge : model,
            usage: usage ?? TokenUsageSnapshot(),
            durationSeconds: durationSeconds,
            isFreePool: agent.isFreePoolAgent,
            purpose: purpose,
            usageReported: usage != nil
        )
        usageEntries.append(entry)
        workspace.appendUsageAsync(entry)
    }

    func clearUsageLedger() {
        guard canModifyData else { return }
        usageEntries.removeAll()
        workspace.saveUsageLedgerAsync([])
        showToast("已清空用量统计记录")
    }

    private func clearWorkspaceDedupCache(forAgentId agentId: String) {
        for key in deliveredContext.keys where key.agentID == agentId {
            deliveredContext.removeValue(forKey: key)
        }
    }

    private func clearWorkspaceDedupCache(forRoomId roomId: UUID) {
        for key in deliveredContext.keys where key.roomID == roomId {
            deliveredContext.removeValue(forKey: key)
        }
    }

    // MARK: - Implicit Floating Todo Board Actions

    private func queueTodoMirror(_ todos: [TaskTodoItem]?, room: TaskRoom) {
        enqueueRoomJob(room.id, canStop: false) { [self] _ in
            guard rooms.first(where: { $0.id == room.id })?.todos == todos else { return }
            if let todos, !todos.isEmpty {
                await workspace.writeWorkspaceTodoAsync(todos, in: room)
            } else {
                await workspace.deleteWorkspaceTodoAsync(in: room)
            }
            refreshGalaxyIndexInBackground(roomId: room.id)
        }
    }

    func toggleTodoItemStatus(_ itemId: UUID, in roomId: UUID) {
        guard canModifyData else { return }
        guard let rIdx = rooms.firstIndex(where: { $0.id == roomId }),
              var list = rooms[rIdx].todos,
              let tIdx = list.firstIndex(where: { $0.id == itemId }) else { return }

        list[tIdx].status = (list[tIdx].status == .done) ? .pending : .done
        rooms[rIdx].todos = list
        let roomCopy = rooms[rIdx]
        persistImmediatelyAsync()
        queueTodoMirror(list, room: roomCopy)
    }

    func dispatchTodoItem(_ item: TaskTodoItem, in roomId: UUID) {
        guard canModifyData else { return }
        guard selectedRoomId == roomId, let rIdx = rooms.firstIndex(where: { $0.id == roomId }),
              var list = rooms[rIdx].todos, let tIdx = list.firstIndex(where: { $0.id == item.id }),
              let target = list[tIdx].assigneeHandle.flatMap(findAgent(byHandle:)) ?? activeOrchestrator else { return }
        list[tIdx].status = .inProgress
        rooms[rIdx].todos = list
        queueTodoMirror(list, room: rooms[rIdx])
        sendUserMessage("@\(target.handle) 请执行当前任务进度板中的这一步：\(list[tIdx].title)",
                        todoAssignment: (item.id, target))
    }

    func dismissRoomTodos(in roomId: UUID) {
        guard canModifyData else { return }
        guard let rIdx = rooms.firstIndex(where: { $0.id == roomId }) else { return }
        rooms[rIdx].todos = nil
        let roomCopy = rooms[rIdx]
        persistImmediatelyAsync()
        enqueueRoomJob(roomId, canStop: false) { [self] _ in
            guard rooms.first(where: { $0.id == roomId })?.todos == nil else { return }
            await workspace.deleteWorkspaceTodoAsync(in: roomCopy)
            refreshGalaxyIndexInBackground(roomId: roomId)
        }
    }

    @Published private(set) var isGalaxyRefreshing = false
    private var pendingGalaxyRooms: Set<UUID> = []
    private var pendingGalaxyPaths: Set<String> = []
    private var pendingGalaxyFullRefresh = false
    private var pendingGalaxyForcedRead = false

    func refreshGalaxyIndexInBackground(roomId: UUID? = nil, invalidating paths: Set<String> = [],
                                         forceFileRefresh: Bool = false) {
        guard storageReadOnlyError == nil else { return }
        pendingGalaxyPaths.formUnion(paths)
        pendingGalaxyForcedRead = pendingGalaxyForcedRead || forceFileRefresh
        if let roomId { pendingGalaxyRooms.insert(roomId) }
        else { pendingGalaxyFullRefresh = true }
        guard !isGalaxyRefreshing else { return }
        isGalaxyRefreshing = true
        Task {
            let engine = GalaxyRAGEngine.shared
            if galaxySnapshot.indexedAt == .distantPast {
                let previous = await engine.currentSnapshotAsync()
                applyGalaxySnapshot(previous)
            }
            while pendingGalaxyFullRefresh || !pendingGalaxyRooms.isEmpty {
                try? await Task.sleep(for: .milliseconds(20))
                let changes = pendingGalaxyFullRefresh ? nil : pendingGalaxyRooms
                let paths = pendingGalaxyPaths
                let forceFileRefresh = pendingGalaxyForcedRead
                pendingGalaxyRooms.removeAll()
                pendingGalaxyPaths.removeAll()
                pendingGalaxyFullRefresh = false
                pendingGalaxyForcedRead = false
                let snapshot = await engine.rebuildIndexAsync(rooms: rooms, changedRoomIDs: changes,
                                                              invalidatedPaths: paths, forceFileRefresh: forceFileRefresh)
                applyGalaxySnapshot(snapshot)
            }
            isGalaxyRefreshing = false
        }
    }

    private func applyGalaxySnapshot(_ snapshot: GalaxySnapshot) {
        guard snapshot.indexedAt > galaxySnapshot.indexedAt else { return }
        let roomIDs = Set(rooms.map { $0.id.uuidString })
        let nodes = snapshot.nodes.filter { node in node.roomId.map(roomIDs.contains) ?? true }
        let ids = Set(nodes.map(\.id))
        let edges = snapshot.edges.filter { ids.contains($0.sourceId) && ids.contains($0.targetId) }
        galaxySnapshot = GalaxySnapshot(nodes: nodes, edges: edges, clusters: snapshot.clusters, indexedAt: snapshot.indexedAt)
    }

    private func workspaceDidChange(_ paths: [String], rescan: Bool) {
        if rescan {
            refreshGalaxyIndexInBackground(forceFileRefresh: true)
            return
        }
        let roomByFolder = Dictionary(rooms.map { ($0.folderName, $0.id) }, uniquingKeysWith: { first, _ in first })
        var affected: [UUID: Set<String>] = [:]
        for path in paths {
            guard let relative = WorkspaceManager.relativePath(of: URL(fileURLWithPath: path), inside: workspace.rootURL) else { continue }
            let components = relative.split(separator: "/")
            if components.first == "Skills" || relative == "MEMORY.md" {
                refreshGalaxyIndexInBackground(invalidating: [path])
                continue
            }
            guard components.first == "Tasks", components.count >= 2,
                  !components.dropFirst(2).contains(where: { $0.hasPrefix(".") }),
                  !["AGENTS.md", "CLAUDE.md", "GEMINI.md"].contains(components.last.map(String.init) ?? ""),
                  let roomId = roomByFolder[String(components[1])] else { continue }
            affected[roomId, default: []].insert(path)
        }
        for (id, paths) in affected { refreshGalaxyIndexInBackground(roomId: id, invalidating: paths) }
    }

    // MARK: - Live Model Catalog Discovery & 1-Click Model Switching

    func refreshModelCatalogsInBackground(forceRefresh: Bool = false) {
        let drivers: [DriverType] = [.codexCLI, .opencodeCLI, .agyCLI, .openAIAPI]
        let overrides = Dictionary(uniqueKeysWithValues: drivers.map { driver in
            let overridePath = agents.first(where: { $0.driver == driver && !$0.binaryPath.isEmpty })?.binaryPath ?? ""
            return (driver, overridePath)
        })
        refreshModelCatalogs(overrides, forceRefresh: forceRefresh)
    }

    func refreshModelCatalog(for driver: DriverType, binaryOverride: String = "", forceRefresh: Bool = false) {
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
    private func syncDynamicOpenCodeFreeAgents(from catalog: DriverModelCatalog) {
        guard canModifyData else { return }
        let liveFreeOptions = catalog.options.filter { $0.id.lowercased().hasPrefix("opencode/") }
        guard !liveFreeOptions.isEmpty else { return }

        let liveIds = Set(liveFreeOptions.map(\.id))
        var changed = false

        // 1. Auto-enable live built-in free models; disable retired ones that OpenCode removed
        for idx in agents.indices where agents[idx].isFreeBuiltin == true {
            let shouldBeEnabled = liveIds.contains(agents[idx].modelId)
            if agents[idx].isEnabled != shouldBeEnabled {
                agents[idx].isEnabled = shouldBeEnabled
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
            persistImmediatelyAsync()
        }
    }

    func modelOptions(for driver: DriverType) -> [ModelOption] {
        if let cat = modelCatalogs[driver], !cat.options.isEmpty {
            return cat.options
        }
        return ModelCatalogService.shared.cachedCatalog(for: driver).options
    }

    /// Agent-scoped safe model options (strictly isolates OpenCode/API members to their own vendor/provider).
    func modelOptions(for agent: AgentConfig, allowAllIfUnscoped: Bool = false) -> [ModelOption] {
        let all = modelOptions(for: agent.driver)
        return ModelCatalogService.shared.filteredModelOptions(
            for: agent,
            from: all,
            allowAllIfUnscoped: allowAllIfUnscoped
        )
    }

    func defaultModelId(for driver: DriverType) -> String? {
        if let def = modelCatalogs[driver]?.defaultModelId, !def.isEmpty {
            return def
        }
        return ModelCatalogService.shared.cachedCatalog(for: driver).defaultModelId
            ?? (driver == .codexCLI ? ModelCatalogService.shared.readCodexDefaultModelFromConfig() : nil)
    }

    func defaultModelId(for agent: AgentConfig) -> String? {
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
    func effectiveModelDisplay(for agent: AgentConfig) -> (shortLabel: String, rawId: String, isDefault: Bool) {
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

    func friendlyModelLabel(for rawId: String, driver: DriverType? = nil) -> String {
        let trimmed = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "CLI 默认" }
        if let driver, let match = modelOptions(for: driver).first(where: { $0.id == trimmed }) {
            return match.displayName
        }
        return ModelCatalogService.shared.friendlyLabel(for: trimmed, driver: driver)
    }

    /// Switches an agent's active model on the fly and clears stale CLI sessions so the next message runs on the new model.
    func switchAgentModel(agentId: String, to newModelId: String) {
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

    func supportedReasoningEfforts(for driver: DriverType, modelId: String) -> [String] {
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

    func effectiveReasoningEffortDisplay(for agent: AgentConfig) -> (shortLabel: String, rawLevel: String, isDefault: Bool) {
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

    func switchAgentReasoningEffort(agentId: String, to newEffort: String) {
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

    /// Non-blocking persistence (serialized on WorkspaceManager's background I/O queue).
    func persist() {
        scheduleDebouncedPersist(delayMs: 60)
    }

    /// Debounced background persistence for rapid UI interactions (room/orchestrator switching).
    func scheduleDebouncedPersist(delayMs: UInt64 = 180) {
        guard storageReadOnlyError == nil, !isSavingCheckpoint else { return }
        persistDebounceTask?.cancel()
        persistDebounceTask = Task { @MainActor [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            }
            guard !Task.isCancelled, let self, self.storageReadOnlyError == nil, !self.isSavingCheckpoint else { return }
            self.workspace.saveStateAsync(self.makePersistedSnapshot())
        }
    }

    private func persistImmediatelyAsync() {
        guard storageReadOnlyError == nil, !isSavingCheckpoint else { return }
        persistDebounceTask?.cancel()
        workspace.saveStateAsync(makePersistedSnapshot())
    }

    func updateStorageStatus(_ notice: WorkspaceManager.StorageNotice) {
        storageWriteError = notice.stateError
        usageWriteError = notice.usageError ?? usageReadError
        if canModifyData { scheduleRoomJobs() }
    }

    @discardableResult
    func finishSaving() async -> [String] {
        if !isLoadingData { persistImmediatelyAsync() }
        return await workspace.flushPersistence()
    }

    @discardableResult
    func prepareToQuit() async -> [String] {
        isQuitting = true
        roomJobs.removeAll()
        undoStates = undoStates.filter { $0.value == .applying }
        for job in runningJobs.values { job.chain.cancelled = true }
        for handle in activeHandles.values { handle.cancel() }
        for handle in watchdogChecks.values { handle.cancel() }
        for handle in automaticTitles.values { handle.cancel() }
        watchdog.stopAll()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !runningJobs.isEmpty && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        return await finishSaving()
    }

    func cancelQuit() {
        isQuitting = false
        if canModifyData { restoreActiveWatchdogs() }
    }

    /// Resolves the latest checkpoint off MainActor and binds it to the originating room.
    func refreshCanUndoForCurrentRoom() {
        undoCheckTask?.cancel()
        guard let room = currentRoom else {
            checkpointPreview = nil
            isLoadingCheckpointPreview = false
            return
        }
        isLoadingCheckpointPreview = true
        let targetRoomId = room.id
        undoCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let files = try? await self.workspace.previewLastRoundUndoAsync(in: room)
            guard !Task.isCancelled, self.currentRoom?.id == targetRoomId else { return }
            self.checkpointPreview = files.map { CheckpointPreview(roomID: targetRoomId, files: $0) }
            self.isLoadingCheckpointPreview = false
        }
    }

    func undoAttributionName(for preview: CheckpointPreview) -> String? {
        guard let room = currentRoom, room.id == preview.roomID,
              let turn = checkpointTurn(preview.files, in: room) else { return nil }
        return room.messages.last(where: { $0.id == turn.replyID && $0.senderType == .agent && !$0.isStreaming })?.senderName
    }

    private func checkpointTurn(_ preview: WorkspaceHistory.UndoPreview, in room: TaskRoom) -> CheckpointChatTurn? {
        preview.roundID.flatMap { room.checkpointTurns?[$0] }
    }

    // MARK: - Room Management (<5ms Instant Switch & Creation)

    @discardableResult
    func createNewRoom(title: String = "新任务", seedWelcome: Bool = false, customMemberIds: [String]? = nil) -> TaskRoom {
        // Pure in-memory room creation (<1ms); uses custom picked crew if provided, otherwise default crew (zero friction).
        let folderName = workspace.generateRoomFolderName()
        let baseIds = customMemberIds ?? defaultCrewIds
        let initialIds = baseIds.filter { id in agents.contains(where: { $0.id == id && $0.isEnabled }) }
        let memberIds = initialIds.isEmpty ? agents.filter(\.isEnabled).map(\.id) : initialIds
        let room = TaskRoom(title: title, folderName: folderName, memberIds: memberIds)
        guard canModifyData else { return room }
        rooms.insert(room, at: 0)
        selectedRoomId = room.id

        let roomRoster = members(in: room)
        workspace.initializeRoomFolderInBackground(folderName: folderName, agents: roomRoster)
        if galaxySnapshot.indexedAt != .distantPast { refreshGalaxyIndexInBackground(roomId: room.id) }
        scheduleDebouncedPersist(delayMs: 120)
        return room
    }

    func selectRoom(_ roomId: UUID) {
        guard selectedRoomId != roomId else { return }
        selectedRoomId = roomId
        scheduleDebouncedPersist(delayMs: 200)
    }

    func deleteRoom(_ room: TaskRoom) {
        guard canModifyData else { return }
        guard undoStates[room.id] != .applying else {
            showToast("检查点回退进行中，请在完成后删除任务。")
            return
        }
        undoStates.removeValue(forKey: room.id)
        watchdogProposals.removeValue(forKey: room.id)
        watchdog.stop(roomId: room.id)
        cancelAllRuns(in: room.id, includeFileJobs: true)
        automaticTitles.removeValue(forKey: room.id)?.cancel()
        runtimeByRoom.removeValue(forKey: room.id)
        reviewsByRoom.removeValue(forKey: room.id)
        clearWorkspaceDedupCache(forRoomId: room.id)
        rooms.removeAll(where: { $0.id == room.id })
        if selectedRoomId == room.id {
            selectedRoomId = rooms.first?.id
        }
        if rooms.isEmpty {
            createNewRoom(title: "新任务")
        }
        // Immediately drop deleted room's stars & doc satellites from memory, then rebuild SQLite galaxy index
        let deletedIdStr = room.id.uuidString
        let remainingNodes = galaxySnapshot.nodes.filter { $0.roomId != deletedIdStr }
        let remainingIds = Set(remainingNodes.map(\.id))
        let remainingEdges = galaxySnapshot.edges.filter { remainingIds.contains($0.sourceId) && remainingIds.contains($0.targetId) }
        galaxySnapshot = GalaxySnapshot(
            nodes: remainingNodes,
            edges: remainingEdges,
            clusters: galaxySnapshot.clusters,
            indexedAt: Date()
        )
        persistImmediatelyAsync()
        refreshGalaxyIndexInBackground(roomId: room.id)
    }

    func selectOrchestrator(_ agentId: String) {
        guard canModifyData else { return }
        guard activeOrchestratorId != agentId else { return }
        activeOrchestratorId = agentId
        scheduleDebouncedPersist(delayMs: 200)
    }

    func openCurrentRoomFolder() {
        guard let room = currentRoom else { return }
        if !canModifyData {
            NSWorkspace.shared.open(workspace.roomDirectory(for: room))
            return
        }
        let agentsSnapshot = agents
        Task {
            let dir = await workspace.ensureRoomReady(for: room, agents: agentsSnapshot)
            _ = NSWorkspace.shared.open(dir)
        }
    }

    func openSharedSkillsFolder() {
        NSWorkspace.shared.open(workspace.sharedSkillsURL)
    }

    func openWorkspaceRootFolder() {
        NSWorkspace.shared.open(workspace.rootURL)
    }

    /// One-click context compression: asks the active orchestrator to distill key consensus into `notes/BRIEF.md`,
    /// resets stale CLI sessions so future turns run in a crisp, low-token context window.
    func compressCurrentRoomContext() {
        guard canModifyData else { return }
        guard !isCompressingContext,
              let room = currentRoom,
              let orchestrator = activeOrchestrator else { return }

        let roomId = room.id
        enqueueRoomJob(roomId) { [self] chain in
            guard let current = rooms.first(where: { $0.id == roomId }), !chain.cancelled else { return }
            compressingRoomIDs.insert(roomId)
            defer { compressingRoomIDs.remove(roomId) }
            let roomDir = await workspace.ensureRoomReady(for: current, agents: members(in: current))
            let previousBrief = await workspace.readWorkspaceBriefAsync(in: current, limit: nil)
            // Older versions could advance the cursor past messages that were never summarized.
            let verifiedBrief = previousBrief.map(Self.briefDigest) == current.verifiedCompressionBrief && previousBrief != nil
            let start = min(max(0, verifiedBrief ? current.verifiedCompressionThrough ?? 0 : 0), current.messages.count)
            let end = current.messages[start...].firstIndex(where: \.isStreaming) ?? current.messages.endIndex
            let messages = current.messages[start..<end].filter { $0.senderType != .system }
            guard !messages.isEmpty else {
                showToast("当前对话还没有可压缩的内容")
                return
            }
            let files = await workspace.listVisibleFilesAsync(in: current)
            let filesLine = files.prefix(25).joined(separator: ", ")
            let handle = ActiveRunHandle(agentId: orchestrator.id, roomId: roomId)
            guard !chain.cancelled else { return }
            let key = "\(roomId.uuidString)-\(orchestrator.id)"
            activeHandles[key] = handle
            setRuntime(.thinking(startedAt: Date(), latestActivity: "正在压缩对话上下文..."), agentId: orchestrator.id, roomId: roomId)
            defer {
                if activeHandles[key] === handle { activeHandles.removeValue(forKey: key) }
                setRuntime(.idle, agentId: orchestrator.id, roomId: roomId)
            }

            var brief = previousBrief ?? ""
            var batches = ContextCompressionBatches(messages: messages)
            while let part = batches.next() {
                guard !chain.cancelled, !handle.isCancelled else { return }
                let prompt = """
                请把此前摘要和本段群聊合并成一份共享任务摘要。保留用户约束、已定结论、关键文件路径、待办与未决事项。
                如果当前片段没有与任务相关的新信息，保留此前摘要。按任务目标、已定结论、关键文件、待办与未决事项分节。
                只输出摘要，控制在 600 字以内。

                【此前摘要】
                \(brief)

                【当前工作区文件】
                \(filesLine.isEmpty ? "（暂无）" : filesLine)

                【待压缩对话片段】
                \(part)
                """
                let result = await runner.run(
                    agent: orchestrator, prompt: prompt, workingDirectory: roomDir, sessionId: nil,
                    readOnly: true, handle: handle, onStreamDelta: { _ in }, onActivity: { _ in }
                )
                recordUsageEntry(roomId: roomId, roomTitle: current.title, agent: orchestrator,
                                 resolvedModelId: result.resolvedModel, usage: result.usage,
                                 durationSeconds: result.durationSeconds, purpose: .compression)
                let candidate = result.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !chain.cancelled, !handle.isCancelled else { return }
                guard result.errorKind == .none, !candidate.isEmpty, candidate.count <= 1600 else {
                    showToast("压缩失败：\(result.errorMessage ?? "摘要为空或超过 1,600 字符，原会话已保留")")
                    return
                }
                brief = candidate
            }

            do {
                guard !chain.cancelled, !handle.isCancelled else { return }
                let checkpoint = try await workspace.beginRound(in: current)
                let briefCard = if !chain.cancelled && !handle.isCancelled {
                    await workspace.saveWorkspaceBriefAsync(brief, in: current, replacing: previousBrief)
                } else {
                    nil as FileCardItem?
                }
                _ = try await workspace.finishRound(checkpoint, in: current)
                guard let briefCard else {
                    if !chain.cancelled { showToast("未保存摘要。请检查任务简报是否在压缩期间被修改。") }
                    return
                }
                guard let idx = rooms.firstIndex(where: { $0.id == roomId }) else { return }
                rooms[idx].agentSessions.removeAll()
                clearWorkspaceDedupCache(forRoomId: roomId)
                rooms[idx].messages.append(ChatMessage(
                    senderType: .system, senderName: "上下文已精简",
                    content: "已将 \(messages.count) 条对话纳入共识摘要，后续回合将使用新会话。",
                    fileCards: [briefCard]
                ))
                rooms[idx].compressedUpToCount = end
                rooms[idx].verifiedCompressionThrough = end
                rooms[idx].verifiedCompressionBrief = Self.briefDigest(brief)
                rooms[idx].updatedAt = Date()
                persistImmediatelyAsync()
                refreshCanUndoForCurrentRoom()
                refreshGalaxyIndexInBackground(roomId: roomId)
                showToast("上下文已压缩并重置会话")
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    private static func briefDigest(_ brief: String) -> String {
        SHA256.hash(data: Data(brief.utf8)).description
    }

    func openFileCard(_ card: FileCardItem) {
        guard let room = currentRoom else { return }
        let fileURL = workspace.roomDirectory(for: room).appendingPathComponent(card.relativePath)
        NSWorkspace.shared.open(fileURL)
    }

    func saveGlobalMemoryAndSync(_ text: String) {
        guard canModifyData else { return }
        let room = currentRoom
        let agentsSnapshot = agents
        Task {
            await workspace.saveGlobalMemoryAsync(text)
            if let room {
                let dir = await workspace.ensureRoomReady(for: room, agents: agentsSnapshot)
                await workspace.syncRoomInfrastructureAsync(at: dir, agents: agentsSnapshot)
            }
            await MainActor.run {
                self.refreshGalaxyIndexInBackground()
                self.showToast("全局记忆已保存并同步全员")
            }
        }
    }

    // MARK: - Agent Roster Management (Hot-Plug New AI)

    func saveAgent(_ config: AgentConfig) {
        guard canModifyData else { return }
        let isNewAgent = !agents.contains(where: { $0.id == config.id })
        if let idx = agents.firstIndex(where: { $0.id == config.id }) {
            let prev = agents[idx]
            agents[idx] = config
            if prev != config {
                configurationRevisions[config.id, default: 0] += 1
                clearWorkspaceDedupCache(forAgentId: config.id)
                for rIdx in rooms.indices {
                    rooms[rIdx].agentSessions.removeValue(forKey: config.id)
                }
            }
        } else {
            agents.append(config)
            if config.isEnabled && !defaultCrewIds.contains(config.id) {
                defaultCrewIds.append(config.id)
            }
        }
        if isNewAgent && config.isEnabled, let rIdx = currentRoomIndex {
            var currentIds = members(in: rooms[rIdx]).map(\.id)
            if !currentIds.contains(config.id) {
                currentIds.append(config.id)
                rooms[rIdx].memberIds = currentIds
            }
        }
        if let room = currentRoom {
            syncCurrentRoomRosterAsync(room: room)
        }
        persistImmediatelyAsync()
        showToast("已保存成员：\(config.name)")
    }

    func deleteAgent(_ agentId: String) {
        guard canModifyData else { return }
        guard agents.count > 1 else {
            showToast("至少保留一位 AI 同事")
            return
        }
        configurationRevisions[agentId, default: 0] += 1
        agents.removeAll(where: { $0.id == agentId })
        if activeOrchestratorId == agentId {
            activeOrchestratorId = orchestratorCandidates.first?.id ?? agents.first?.id ?? ""
        }
        persistImmediatelyAsync()
    }

    // MARK: - File Drag & Drop + Async Undo Snapshot

    func attachFiles(_ urls: [URL], roomId: UUID? = nil) {
        guard canModifyData, !urls.isEmpty else { return }
        let target = roomId ?? currentRoom?.id
        guard let room = rooms.first(where: { $0.id == target }) else { return }
        let roomId = room.id
        let agentsSnapshot = agents

        enqueueRoomJob(room.id, canStop: false) { [self] _ in
            _ = await workspace.ensureRoomReady(for: room, agents: agentsSnapshot)
            var cards: [FileCardItem] = []
            for url in urls {
                if let card = await workspace.copyAttachmentAsync(url, into: room) {
                    cards.append(card)
                }
            }
            guard !cards.isEmpty else { return }

            await MainActor.run {
                guard let idx = self.rooms.firstIndex(where: { $0.id == roomId }) else { return }
                let names = cards.map(\.fileName).joined(separator: "、")
                let msg = ChatMessage(
                    senderType: .system,
                    agentId: nil,
                    senderName: "共享文件",
                    content: "已放入当前任务共享区：\(names)",
                    fileCards: cards
                )
                self.rooms[idx].messages.append(msg)
                self.rooms[idx].updatedAt = Date()
                self.persistImmediatelyAsync()
                self.refreshGalaxyIndexInBackground(roomId: roomId)
            }

            _ = await workspace.createSilentSnapshotAsync(in: room, label: "attach files")
            await MainActor.run {
                self.refreshCanUndoForCurrentRoom()
            }
        }
    }

    func undoLastRoundInCurrentRoom(preview: CheckpointPreview? = nil, includeChatTurn: Bool = false) {
        guard canModifyData, let room = currentRoom, undoStates.isEmpty,
              let preview = preview ?? currentCheckpointPreview, preview.roomID == room.id else { return }
        if includeChatTurn, undoAttributionName(for: preview) == nil {
            showToast("这个检查点只能恢复文件。")
            return
        }
        undoStates[room.id] = .queued
        showToast(includeChatTurn ? "正在回退文件与本轮对话…" : "正在撤回上一轮文件改动…")

        enqueueRoomJob(room.id, canStop: false) { [self] _ in
            guard undoStates[room.id] == .queued else { return }
            undoStates[room.id] = .applying
            defer {
                undoStates.removeValue(forKey: room.id)
                refreshCanUndoForCurrentRoom()
            }

            do {
                let current = rooms.first(where: { $0.id == room.id })
                guard let current else { return }
                let turn = checkpointTurn(preview.files, in: current)
                if includeChatTurn {
                    guard let turn, current.messages.contains(where: {
                        $0.id == turn.replyID && $0.senderType == .agent && !$0.isStreaming
                    }) else { throw WorkspaceHistory.Failure.stalePreview }
                }
                let undo = try await workspace.applyCheckpointUndo(in: current, expectedAfter: preview.files.after)
                let changes = undo.preview.changes
                let todoFileChanged = changes.contains { $0.path == "notes/TODO.md" }
                let diskTodos = todoFileChanged ? await workspace.readWorkspaceTodoAsync(in: current) : nil
                guard let idx = rooms.firstIndex(where: { $0.id == room.id }) else {
                    throw WorkspaceHistory.Failure.pendingRecovery
                }
                let original = rooms[idx]
                let actor = includeChatTurn ? turn.flatMap { entry in
                    original.messages.first(where: { $0.id == entry.replyID })?.senderName
                } : nil
                let summaryText = Self.formatUndoSummary(changes)
                let notice = actor.map { "已回退检查点（撤回 \($0) 的本轮对话与文件改动）：\(summaryText)" }
                    ?? "已撤回上一轮文件改动：\(summaryText)"
                let message = ChatMessage(senderType: .system, agentId: nil, senderName: "检查点回退", content: notice)
                let briefFileChanged = changes.contains { $0.path == "notes/BRIEF.md" }

                func applyingState(to room: TaskRoom) -> TaskRoom {
                    var updated = room
                    if briefFileChanged { Self.clearCheckpointCompression(in: &updated) }
                    if todoFileChanged {
                        let preservedIDs = room.todos == turn?.todosAfter ? turn?.todosBefore : room.todos
                        updated.todos = diskTodos.map { TaskTodoItem.merging($0, into: preservedIDs ?? [], replacingPlan: true) }
                    } else if includeChatTurn, let turn, room.todos == turn.todosAfter {
                        updated.todos = turn.todosBefore
                    }
                    if includeChatTurn, let turn,
                       let replyIndex = updated.messages.firstIndex(where: { $0.id == turn.replyID }) {
                        // Providers can mutate saved sessions in place; old IDs cannot restore their content.
                        for message in updated.messages[replyIndex...] {
                            if let id = message.agentId { updated.agentSessions.removeValue(forKey: id) }
                        }
                        let removeUser = turn.userMessageID.flatMap { id in
                            updated.messages.contains { $0.id != turn.replyID && $0.sourceUserMessageID == id } ? nil : id
                        }
                        let userIndex = removeUser.flatMap { id in updated.messages.firstIndex { $0.id == id } }
                        if min(replyIndex, userIndex ?? replyIndex) < (updated.compressedUpToCount ?? 0) {
                            Self.clearCheckpointCompression(in: &updated)
                        }
                        updated.messages.removeAll { $0.id == turn.replyID || $0.id == removeUser }
                    } else if let turn, let replyIndex = updated.messages.firstIndex(where: { $0.id == turn.replyID }) {
                        // Retain the conversation, but its reverted files are no longer evidence for the next review.
                        updated.messages[replyIndex].workspaceChanges = []
                    }
                    if let roundID = undo.preview.roundID { updated.checkpointTurns?.removeValue(forKey: roundID) }
                    updated.messages.append(message)
                    updated.updatedAt = message.timestamp
                    updated.lastAppliedUndo = undo.preview.after
                    return updated
                }

                isSavingCheckpoint = true
                persistDebounceTask?.cancel()
                defer {
                    isSavingCheckpoint = false
                    persistImmediatelyAsync()
                }
                // Publish the SQLite receipt before changing live state. Regular saves are paused
                // until the receipt result is known, so a failed receipt cannot leak into a later save.
                var persisted = makePersistedSnapshot()
                persisted.rooms[idx] = applyingState(to: original)
                do {
                    try await workspace.saveUndoState(persisted)
                } catch let storageFailure {
                    do { try await workspace.compensateCheckpointUndo(undo, in: current) }
                    catch { throw WorkspaceHistory.Failure.pendingRecovery }
                    throw storageFailure
                }
                let currentIdx = rooms.firstIndex(where: { $0.id == room.id })
                if let currentIdx {
                    let previousTodos = rooms[currentIdx].todos
                    rooms[currentIdx] = applyingState(to: rooms[currentIdx])
                    clearWorkspaceDedupCache(forRoomId: room.id)
                    if !todoFileChanged, previousTodos != rooms[currentIdx].todos {
                        queueTodoMirror(rooms[currentIdx].todos, room: rooms[currentIdx])
                    }
                }
                try await workspace.finalizeCheckpointUndo(undo, in: current)
                let roomDir = workspace.roomDirectory(for: current)
                let invalidatedPaths = Set(changes.map { roomDir.appendingPathComponent($0.path).path })
                refreshGalaxyIndexInBackground(roomId: room.id, invalidating: invalidatedPaths)
                showToast(notice)
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    nonisolated private static func clearCheckpointCompression(in room: inout TaskRoom) {
        room.compressedUpToCount = nil
        room.verifiedCompressionThrough = nil
        room.verifiedCompressionBrief = nil
        room.agentSessions.removeAll()
    }

    private static func formatUndoSummary(_ changes: [WorkspaceHistory.Change]) -> String {
        let visible = changes.filter {
            !$0.path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) &&
                !["AGENTS.md", "CLAUDE.md", "GEMINI.md"].contains($0.path)
        }
        let target = visible.isEmpty ? changes : visible
        let parts = target.prefix(4).map { change -> String in
            let name = (change.path as NSString).lastPathComponent
            switch change.kind {
            case .added: return "已删除 \(name)"
            case .modified: return "已恢复 \(name)"
            case .deleted: return "已找回 \(name)"
            }
        }
        let joined = parts.joined(separator: "、")
        if target.count > 4 {
            return "\(joined) 等 \(target.count) 个文件"
        }
        return joined.isEmpty ? "工作区文件已还原" : joined
    }

    // MARK: - Sending Messages, Explicit Review Detection & @Mention / Auto-Relay Routing

    func sendUserMessage(_ rawText: String) {
        sendUserMessage(rawText, todoAssignment: nil)
    }

    private func sendUserMessage(_ rawText: String, todoAssignment: (UUID, AgentConfig)?) {
        guard canModifyData else { return }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = currentRoomIndex else { return }

        // Auto-title fresh rooms from first user message
        if rooms[idx].title == "新任务" || rooms[idx].title == "欢迎工作台" {
            let cleanTitle = trimmed
                .replacingOccurrences(of: #"@\S+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTitle.isEmpty {
                rooms[idx].title = String(cleanTitle.prefix(16))
            }
        }

        let userMsg = ChatMessage(
            senderType: .user,
            agentId: nil,
            senderName: "我",
            content: trimmed
        )
        rooms[idx].messages.append(userMsg)
        rooms[idx].updatedAt = Date()
        persistImmediatelyAsync()

        let roomId = rooms[idx].id

        // 1. Implicit Watchdog setup from natural chat (e.g. "@neon 做项目；@gpt 每隔1小时检查死循环")
        if todoAssignment == nil, let proposal = WatchdogService.detectWatchdogProposal(
            in: trimmed,
            roomId: roomId,
            agents: agents
        ) {
            watchdogProposals[roomId] = proposal
            if let target = agents.first(where: { $0.id == proposal.targetAgentId }) {
                enqueueRoomJob(roomId, userMessageID: userMsg.id) { [self] chain in
                    await executeTurn(
                        roomId: roomId,
                        agent: target,
                        instruction: trimmed,
                        isRelay: false,
                        forceNewSession: false,
                        reviewState: nil,
                        chain: chain
                    )
                }
                return
            }
        }

        // 2. Parse explicit @mentions
        let mentionedAgents = todoAssignment.map { [$0.1] } ?? parseMentionedAgents(in: trimmed)

        // 3. Detect explicit review/audit prompt (e.g. "@gpt 审查 @neon" / "@gpt 帮我检查")
        //    Routes to the reviewing supervisor and activates the implicit Dynamic Island review pill!
        if todoAssignment == nil, let explicitReview = WatchdogService.detectExplicitReview(
            in: trimmed,
            mentionedAgents: mentionedAgents,
            allAgents: agents,
            recentMessages: rooms[idx].messages
        ) {
            let reviewState = ActiveReviewState(
                roomId: roomId,
                kind: .explicitReview,
                supervisorAgentId: explicitReview.supervisor.id,
                supervisorName: explicitReview.supervisor.name,
                targetAgentId: explicitReview.target?.id,
                targetName: explicitReview.target?.name ?? "当前任务",
                accent: explicitReview.supervisor.accent,
                stageLabel: "正在审阅改动与输出"
            )
            enqueueRoomJob(roomId, userMessageID: userMsg.id) { [self] chain in
                await executeTurn(
                    roomId: roomId,
                    agent: explicitReview.supervisor,
                    instruction: trimmed,
                    isRelay: false,
                    forceNewSession: false,
                    reviewState: reviewState,
                    chain: chain
                )
            }
            return
        }

        // 4. Standard routing: explicit @mentions or currently selected orchestrator
        let targets: [AgentConfig]
        if mentionedAgents.isEmpty {
            if let orch = activeOrchestrator {
                targets = [orch]
            } else {
                showToast("请先启用至少一位 AI 成员")
                return
            }
        } else {
            targets = mentionedAgents
            // Ensure explicitly @mentioned agents are registered in this room's visible roster
            var currentIds = members(in: rooms[idx]).map(\.id)
            var rosterChanged = false
            for t in targets where !currentIds.contains(t.id) {
                currentIds.append(t.id)
                rosterChanged = true
            }
            if rosterChanged {
                rooms[idx].memberIds = currentIds
                persistImmediatelyAsync()
            }
        }

        // 5. If user explicitly sent a numbered multi-step assignment with >=2 known @handles,
        //    populate the floating Todo board immediately (instead of waiting for a later orchestrator turn).
        if todoAssignment == nil {
            let existingTodos = rooms[idx].todos ?? []
            let canReplaceExisting = existingTodos.isEmpty || existingTodos.allSatisfy { $0.status == .done }
            if canReplaceExisting {
                let rosterHandles = Set(members(in: rooms[idx]).map { $0.handle.lowercased() })
                let userPlan = WorkspaceManager.extractNaturalNumberedPlan(from: trimmed, knownHandles: rosterHandles)
                if userPlan.count >= 2 {
                    rooms[idx].todos = userPlan
                    persistImmediatelyAsync()
                    queueTodoMirror(userPlan, room: rooms[idx])
                }
            }
        }

        enqueueRoomJob(roomId, userMessageID: userMsg.id) { [self] chain in
            for target in targets {
                if chain.cancelled { break }
                // Deduplicate: if an earlier agent already handed off to this target via [[NEXT]] relay,
                // never re-run the same target a second time for the same user message!
                if chain.visitedAgentIds.contains(target.id) { continue }
                await executeTurn(
                    roomId: roomId,
                    agent: target,
                    instruction: trimmed,
                    isRelay: false,
                    forceNewSession: false,
                    reviewState: nil,
                    chain: chain,
                    todoItemID: todoAssignment?.0
                )
            }
        }
    }

    func stopCurrentRoomRuns() {
        guard let room = currentRoom else { return }
        cancelAllRuns(in: room.id)
        showToast("正在停止当前任务")
    }

    private func cancelAllRuns(in roomId: UUID, includeFileJobs: Bool = false) {
        roomJobs.removeAll { $0.roomId == roomId && ($0.canStop || includeFileJobs) }
        if let job = runningJobs[roomId], job.canStop || includeFileJobs {
            job.chain.cancelled = true
        }
        for handle in activeHandles.values where handle.roomId == roomId {
            handle.cancel()
        }
        watchdogChecks[roomId]?.cancel()
        updateOccupiedRooms()
    }

    // MARK: - Core Agent Execution + Explicit [[NEXT: @handle | ...]] Relay

    private func executeTurn(
        roomId: UUID,
        agent requestedAgent: AgentConfig,
        instruction: String,
        isRelay: Bool,
        forceNewSession: Bool,
        reviewState: ActiveReviewState?,
        chain: RunChain,
        usagePurpose: UsagePurpose = .conversation,
        todoItemID: UUID? = nil,
        reviewSourceReplyID: UUID? = nil
    ) async {
        guard canModifyData, !chain.cancelled, await workspace.flushChatBeforeRunning(),
              canModifyData, !chain.cancelled, let rIdx = rooms.firstIndex(where: { $0.id == roomId }),
              let agent = agents.first(where: { $0.id == requestedAgent.id && $0.isEnabled }) else { return }
        let queuedRequestIndex = chain.locateUserMessage(in: rooms[rIdx].messages)
        guard chain.userMessageID == nil || queuedRequestIndex != nil else { return }
        chain.visitedAgentIds.insert(agent.id)
        let configurationRevision = configurationRevisions[agent.id, default: 0]
        let effectivePermission = permissionMode
        let isOrchestrator = agent.id == chain.orchestratorID

        // 1. Instant UI feedback (<1ms on MainActor) before any background filesystem/git prep
        let msgId = UUID()
        let initialModelId = effectiveModelDisplay(for: agent).rawId
        let initialEffort = effectiveReasoningEffortDisplay(for: agent).rawLevel
        let placeholder = ChatMessage(
            id: msgId,
            senderType: .agent,
            agentId: agent.id,
            senderName: agent.name,
            content: "",
            activities: [],
            isStreaming: true,
            resolvedModel: initialModelId.isEmpty ? nil : initialModelId,
            resolvedReasoningEffort: initialEffort.isEmpty ? nil : initialEffort,
            sourceUserMessageID: chain.userMessageID
        )
        let live = LiveChatMessage(placeholder, roomId: roomId)
        liveMessages[msgId] = live
        rooms[rIdx].messages.append(placeholder)
        persistImmediatelyAsync()
        setRuntime(.thinking(startedAt: Date(), latestActivity: reviewState?.stageLabel ?? (isRelay ? "已接单处理中..." : "准备中...")),
                   agentId: agent.id, roomId: roomId)
        if let reviewState { reviewsByRoom[roomId] = reviewState }

        let handleKey = "\(roomId.uuidString)-\(agent.id)"
        let handle = ActiveRunHandle(agentId: agent.id, roomId: roomId)
        activeHandles[handleKey] = handle
        defer {
            liveMessages.removeValue(forKey: msgId)
            if activeHandles[handleKey] === handle { activeHandles.removeValue(forKey: handleKey) }
            if let reviewState, reviewsByRoom[roomId]?.id == reviewState.id { reviewsByRoom.removeValue(forKey: roomId) }
        }

        let roomSnapshot = rooms[rIdx]
        let existingSessionId = forceNewSession ? nil : roomSnapshot.agentSessions[agent.id]
        let roomRoster = members(in: roomSnapshot)
        let roomDir = await workspace.ensureRoomReady(for: roomSnapshot, agents: roomRoster)
        await workspace.syncRoomInfrastructureAsync(at: roomDir, agents: roomRoster)
        let writeAccess = reviewState == nil && effectivePermission != .safe && agent.driver != .openAIAPI
        let checkpoint: WorkspaceHistory.Round?
        do {
            checkpoint = writeAccess && !handle.isCancelled ? try await workspace.beginRound(in: roomSnapshot) : nil
        } catch {
            if let index = rooms.firstIndex(where: { $0.id == roomId }),
               let message = rooms[index].messages.firstIndex(where: { $0.id == msgId }) {
                let detail = "无法建立本轮恢复点：\(error.localizedDescription)"
                rooms[index].messages[message].content = detail
                rooms[index].messages[message].isStreaming = false
                rooms[index].messages[message].isError = true
                setRuntime(.error(detail), agentId: agent.id, roomId: roomId)
                persistImmediatelyAsync()
            }
            return
        }
        let visibleFiles = await workspace.listVisibleFilesAsync(in: roomSnapshot)
        let workspaceBrief = await workspace.readWorkspaceBriefAsync(in: roomSnapshot)
        let globalMemory = existingSessionId == nil ? await workspace.readGlobalMemoryAsync() : ""
        let recalledHistory = (isOrchestrator || existingSessionId == nil) && !handle.isCancelled
            ? await GalaxyRAGEngine.shared.recallContextBlockAsync(for: instruction, currentRoomId: roomId)
            : nil

        let taskInstruction = todoItemID.map { id in
            "\(instruction)\n只有实际完成该步骤后，才在回复末尾单独写 [[TODO-DONE: \(id.uuidString)]]。只汇报进度或需要补资料时不要写该标记。"
        } ?? instruction
        let contextKey = ConversationKey(roomID: roomId, agentID: agent.id)
        let previousContext = deliveredContext[contextKey].flatMap { $0.sessionID == existingSessionId ? $0 : nil }
        let cappedFiles = visibleFiles.prefix(25)
        let filesLine = cappedFiles.isEmpty
            ? "（暂无文件）"
            : cappedFiles.joined(separator: ", ") + (visibleFiles.count > 25 ? " ...共 \(visibleFiles.count) 个" : "")
        let promptContext = PromptContext(
            files: filesLine,
            brief: workspaceBrief.flatMap { $0.isEmpty ? nil : $0 },
            todo: roomSnapshot.todos.flatMap { $0.isEmpty ? nil : WorkspaceManager.formatTodoMarkdown($0) }
        )
        let reviewEvidence = reviewState.map {
            ReviewEvidence(review: $0, responseID: reviewSourceReplyID, room: roomSnapshot, instruction: instruction)
        }
        let reviewPrompt: String?
        if let reviewState, let reviewEvidence {
            let changes = await reviewFileChanges(for: reviewEvidence.subject, in: roomSnapshot)
            reviewPrompt = reviewEvidence.prompt(targetName: reviewState.targetName, changes: changes)
        } else {
            reviewPrompt = nil
        }
        let compiledPrompt = buildLeanPrompt(
            for: agent,
            room: roomSnapshot,
            instruction: taskInstruction,
            context: promptContext,
            previousContext: previousContext,
            globalMemory: globalMemory,
            recalledHistory: recalledHistory,
            isOrchestrator: isOrchestrator,
            hasExistingSession: existingSessionId != nil,
            queuedRequestIndex: queuedRequestIndex,
            includeRequestInHistory: isRelay,
            reviewPrompt: reviewPrompt
        )

        let events = PendingChatEvents()
        if !handle.isCancelled {
            setRuntime(.thinking(startedAt: handle.startedAt, latestActivity: "执行中..."), agentId: agent.id, roomId: roomId)
        }
        let streamUpdate = Task { [weak self, weak live] in
            let clock = ContinuousClock()
            var saveAt = clock.now.advanced(by: .seconds(2))
            var dirty = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let live else { return }
                let batch = events.drain()
                dirty = dirty || !batch.text.isEmpty || !batch.thinking.isEmpty || !batch.activities.isEmpty
                live.append(batch)
                if dirty && clock.now >= saveAt {
                    self?.persistImmediatelyAsync()
                    dirty = false
                    saveAt = clock.now.advanced(by: .seconds(2))
                }
            }
        }
        var result = await runner.run(
            agent: agent, prompt: compiledPrompt, workingDirectory: roomDir, sessionId: existingSessionId,
            readOnly: reviewState != nil, permissionMode: effectivePermission, handle: handle,
            onStreamDelta: { events.append(text: $0) },
            onActivity: { events.append(activity: $0) },
            onThinkingDelta: { events.append(thinking: $0) },
            onUsageUpdate: { events.update(usage: $0) }
        )
        recordUsageEntry(roomId: roomId, roomTitle: roomSnapshot.title, agent: agent,
                         resolvedModelId: result.resolvedModel, usage: result.usage,
                         durationSeconds: result.durationSeconds, purpose: usagePurpose)
        streamUpdate.cancel()
        live.append(events.drain())

        var changedCards: [FileCardItem] = []
        var fileChanges: [WorkspaceHistory.Change] = []
        var recordedWorkspaceChanges: [ReviewFileChange]?
        if let checkpoint {
            do {
                let finished = try await workspace.finishRound(checkpoint, in: roomSnapshot)
                changedCards = finished.cards
                fileChanges = finished.changes
                recordedWorkspaceChanges = fileChanges.map(ReviewFileChange.init)
            } catch {
                result.errorKind = .generic
                result.errorMessage = "本轮文件未完成核对，已保留恢复点：\(error.localizedDescription)"
            }
        }
        if activeHandles[handleKey] === handle { activeHandles.removeValue(forKey: handleKey) }

        let (textWithoutTodo, parsedTodos) = parseTodoBlock(from: result.finalText)
        let (reply, relayDirective) = parseRelayDirective(from: textWithoutTodo)
        let completionMarker = todoItemID.map { "[[TODO-DONE: \($0.uuidString)]]" }
        let completedLine = completionMarker.flatMap { marker in
            trailingControlLine(in: reply).flatMap { $0.text == marker ? $0 : nil }
        }
        let explicitlyCompleted = completedLine != nil
        let cleanText = (completedLine.map { reply[..<$0.start] } ?? reply[...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var diskTodos: [TaskTodoItem]?
        let todoFileChanged = fileChanges.contains { $0.path == "notes/TODO.md" }
        if parsedTodos == nil, result.errorKind == .none,
           todoFileChanged {
            diskTodos = await workspace.readWorkspaceTodoAsync(in: roomSnapshot)
        }

        guard let finalRoomIdx = rooms.firstIndex(where: { $0.id == roomId }),
              let finalMsgIdx = rooms[finalRoomIdx].messages.firstIndex(where: { $0.id == msgId }) else { return }
        var acceptedRelay: (directive: RelayDirective, target: AgentConfig)?
        var relayRejection: String?
        if let relayDirective, result.errorKind == .none, !chain.cancelled, !handle.isCancelled {
            if chain.hops >= chain.maxHops {
                relayRejection = "已达到自动接力上限（\(chain.maxHops) 跳），已暂停派发给 @\(relayDirective.targetHandle)。"
            } else if let target = findAgent(byHandle: relayDirective.targetHandle, in: members(in: rooms[finalRoomIdx])),
                      target.id != agent.id {
                acceptedRelay = (relayDirective, target)
            } else {
                relayRejection = "未派发给 @\(relayDirective.targetHandle)。接力需要由当前房间的另一位启用成员接手。"
            }
        }
        rooms[finalRoomIdx].messages[finalMsgIdx].activities = live.message.activities

        let todosBefore = rooms[finalRoomIdx].todos
        var relayedTodoItemID: UUID?
        if result.errorKind == .none, !chain.cancelled {
            let existing = rooms[finalRoomIdx].todos ?? []
            var plan = existing
            if let update = parsedTodos ?? diskTodos, update.count >= 2 || !existing.isEmpty {
                plan = TaskTodoItem.merging(update, into: existing, replacingPlan: diskTodos != nil || update.count >= 2)
            } else if isOrchestrator, todoItemID == nil {
                let knownHandles = Set(roomRoster.map { $0.handle.lowercased() })
                let inferred = WorkspaceManager.extractNaturalNumberedPlan(from: cleanText, knownHandles: knownHandles)
                // Passively inferred steps can start a plan. They cannot rewrite an existing plan.
                if inferred.count >= 2, existing.isEmpty {
                    plan = inferred
                }
            }
            if explicitlyCompleted, let todoItemID, let item = plan.firstIndex(where: { $0.id == todoItemID }) {
                plan[item].status = .done
            }
            if let nextHandle = acceptedRelay?.target.handle.lowercased() {
                let nextSteps = plan.indices.filter {
                    plan[$0].assigneeHandle?.lowercased() == nextHandle && plan[$0].status != .done
                }
                if nextSteps.count == 1, let next = nextSteps.first {
                    plan[next].status = .inProgress
                    relayedTodoItemID = plan[next].id
                }
            }
            if plan != existing {
                rooms[finalRoomIdx].todos = plan
                if !todoFileChanged {
                    queueTodoMirror(plan, room: rooms[finalRoomIdx])
                }
            }
        }

        if let checkpoint, !fileChanges.isEmpty {
            if rooms[finalRoomIdx].checkpointTurns == nil { rooms[finalRoomIdx].checkpointTurns = [:] }
            rooms[finalRoomIdx].checkpointTurns?[checkpoint.id] = CheckpointChatTurn(
                replyID: msgId, userMessageID: chain.userMessageID, todosBefore: todosBefore,
                todosAfter: rooms[finalRoomIdx].todos
            )
            if currentRoom?.id == roomId { refreshCanUndoForCurrentRoom() }
        }

        rooms[finalRoomIdx].messages[finalMsgIdx].isStreaming = false
        rooms[finalRoomIdx].messages[finalMsgIdx].durationSeconds = result.durationSeconds
        rooms[finalRoomIdx].messages[finalMsgIdx].fileCards = changedCards
        rooms[finalRoomIdx].messages[finalMsgIdx].workspaceChanges = recordedWorkspaceChanges
        let finalThinking = result.thinkingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalThinking.isEmpty {
            rooms[finalRoomIdx].messages[finalMsgIdx].thinkingContent = finalThinking.count > 8000
                ? String(finalThinking.suffix(8000))
                : finalThinking
        } else if let liveThink = live.message.thinkingContent?.trimmingCharacters(in: .whitespacesAndNewlines), !liveThink.isEmpty {
            rooms[finalRoomIdx].messages[finalMsgIdx].thinkingContent = liveThink
        }
        if let actualModel = result.resolvedModel, !actualModel.isEmpty {
            rooms[finalRoomIdx].messages[finalMsgIdx].resolvedModel = actualModel
        }
        if let actualEffort = result.resolvedReasoningEffort, !actualEffort.isEmpty {
            rooms[finalRoomIdx].messages[finalMsgIdx].resolvedReasoningEffort = actualEffort
        }
        if let usage = result.usage, usage.hasData {
            rooms[finalRoomIdx].messages[finalMsgIdx].usage = usage
        }

        if result.errorKind != .none {
            rooms[finalRoomIdx].messages[finalMsgIdx].isError = (result.errorKind != .cancelled)
            let errNote = result.errorMessage ?? "执行中断"
            if cleanText.isEmpty {
                rooms[finalRoomIdx].messages[finalMsgIdx].content = errNote
            } else {
                rooms[finalRoomIdx].messages[finalMsgIdx].content = cleanText + "\n\n> \(errNote)"
            }
            if result.errorKind == .rateLimited {
                setRuntime(.rateLimited(retryAt: Date().addingTimeInterval(600), detail: errNote), agentId: agent.id, roomId: roomId)
            } else if result.errorKind == .cancelled {
                setRuntime(.idle, agentId: agent.id, roomId: roomId)
            } else {
                setRuntime(.error(errNote), agentId: agent.id, roomId: roomId)
            }
            persistImmediatelyAsync()
            if checkpoint != nil { refreshGalaxyIndexInBackground(roomId: roomId) }
            return
        }

        let silentEmptyTurn = cleanText.isEmpty && fileChanges.isEmpty && relayDirective == nil && !explicitlyCompleted && parsedTodos == nil
        if silentEmptyTurn {
            let note = "本轮未收到有效回复且工作区无文件变动（可能被工具权限拦截、上下文超限或上游静默中断），建议重试或切换同事。"
            rooms[finalRoomIdx].messages[finalMsgIdx].isError = true
            rooms[finalRoomIdx].messages[finalMsgIdx].content = note
            rooms[finalRoomIdx].updatedAt = Date()
            setRuntime(.error(note), agentId: agent.id, roomId: roomId)
            persistImmediatelyAsync()
            return
        }

        if configurationRevision == configurationRevisions[agent.id, default: 0], !chain.cancelled,
           let newSid = result.sessionId, !newSid.isEmpty, !handle.isCancelled {
            rooms[finalRoomIdx].agentSessions[agent.id] = newSid
            deliveredContext[contextKey] = DeliveredContext(sessionID: newSid, responseID: msgId, values: promptContext)
        }
        let storedText = cleanText.isEmpty ? (relayRejection ?? "（已完成操作，未输出额外文本）") : cleanText
        rooms[finalRoomIdx].messages[finalMsgIdx].content = storedText
        if !chain.cancelled, !handle.isCancelled {
            rooms[finalRoomIdx].messages[finalMsgIdx].reviewReceipt = reviewEvidence?.receipt
        }
        rooms[finalRoomIdx].messages[finalMsgIdx].relayTarget = acceptedRelay?.target.handle
        if let relayRejection, !cleanText.isEmpty {
            rooms[finalRoomIdx].messages.append(ChatMessage(
                senderType: .system, agentId: nil, senderName: "接力保护", content: relayRejection
            ))
        }
        rooms[finalRoomIdx].updatedAt = Date()
        setRuntime(.idle, agentId: agent.id, roomId: roomId)
        persistImmediatelyAsync()
        refreshGalaxyIndexInBackground(roomId: roomId)
        maybeAutoSummarizeRoomTitle(roomId: roomId, fallbackAgent: agent)

        if let acceptedRelay, !chain.cancelled, !handle.isCancelled {
            let (relay, nextAgent) = acceptedRelay
            chain.hops += 1

            // Keep the review banner and the user's selected write policy for mixed editing requests.
            let relayLower = relay.instruction.lowercased()
            let hasReviewVerb = ["审查", "审阅", "复核", "审计", "检查", "验收", "review", "audit"].contains(where: { relayLower.contains($0) })
            let hasWriteVerb = ["修订", "修改", "更新", "写入", "合并", "补全", "落盘", "改写", "直接改", "fix", "edit", "update", "write"].contains(where: { relayLower.contains($0) })
            let isRelayReview = hasReviewVerb && !hasWriteVerb
            let relayReviewState: ActiveReviewState? = isRelayReview ? ActiveReviewState(
                roomId: roomId,
                kind: .explicitReview,
                supervisorAgentId: nextAgent.id,
                supervisorName: nextAgent.name,
                targetAgentId: agent.id,
                targetName: agent.name,
                accent: nextAgent.accent,
                stageLabel: "正在审阅 \(agent.name) 的产出"
            ) : nil

            await executeTurn(
                roomId: roomId,
                agent: nextAgent,
                instruction: "（由 \(agent.name) 派单）\(relay.instruction)",
                isRelay: true,
                forceNewSession: false,
                reviewState: relayReviewState,
                chain: chain,
                todoItemID: relayedTodoItemID,
                reviewSourceReplyID: relayReviewState == nil ? nil : msgId
            )
        }
    }

    // MARK: - Automatic Background Room Title Summarization (Aligned with ChatGPT / agy)

    private static let placeholderTitleKeywords: [String] = [
        "待明确", "未明确", "待确认", "具体任务", "打招呼", "问候", "寒暄", "新任务", "欢迎工作台", "暂无"
    ]

    private static let pureGreetingWords: Set<String> = [
        "你好", "您好", "哈喽", "嗨", "在吗", "在不在", "测试", "test", "hi", "hello", "hey", "ok", "好的", "嗯", "收到"
    ]

    private func isPlaceholderTitle(_ title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.count <= 2 { return true }
        if Self.pureGreetingWords.contains(t.lowercased()) { return true }
        return Self.placeholderTitleKeywords.contains(where: { t.contains($0) })
    }

    private func substantiveUserMessages(in messages: [ChatMessage]) -> [String] {
        messages.compactMap { msg -> String? in
            guard msg.senderType == .user else { return nil }
            let stripped = msg.content
                .replacingOccurrences(of: #"@([A-Za-z0-9_\-\u4e00-\u9fa5]+)"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            guard stripped.count >= 6 else { return nil }
            if Self.pureGreetingWords.contains(stripped.lowercased()) { return nil }
            return msg.content
        }
    }

    private func maybeAutoSummarizeRoomTitle(roomId: UUID, fallbackAgent: AgentConfig) {
        guard canModifyData else { return }
        guard automaticTitles[roomId] == nil,
              let idx = rooms.firstIndex(where: { $0.id == roomId }) else { return }

        // Allow re-summarizing if a previous greeting-only turn left a placeholder title like "待明确具体任务"
        let titleStillNeedsSummary = rooms[idx].hasAutoTitled != true || isPlaceholderTitle(rooms[idx].title)
        guard titleStillNeedsSummary else { return }

        let meaningfulUsers = substantiveUserMessages(in: rooms[idx].messages)
        let agentMsgs = rooms[idx].messages.filter { $0.senderType == .agent && !$0.isError && !$0.isStreaming && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        // Don't lock title on pure greeting ("你好" / "@dsfree"); wait until a real task prompt exists!
        guard !meaningfulUsers.isEmpty, !agentMsgs.isEmpty else { return }

        // Mark optimistically while running; if output is still a placeholder we'll unlock it below
        rooms[idx].hasAutoTitled = true
        let roomSnapshot = rooms[idx]

        let userSnippet = meaningfulUsers.suffix(3).map { String($0.prefix(220)) }.joined(separator: "\n")
        let replySnippet = String((agentMsgs.last?.content ?? "").prefix(360))

        let titlePrompt = """
        请根据以下对话中的核心任务，总结一个简洁精准的中文任务标题。
        严格要求：
        1. 长度控制在 4 到 12 个汉字（英文专有名词可保留）；
        2. 直指核心任务主题（例如「商铺开业筹备清单」「保安劳动合同起草」），禁止输出“待明确具体任务”“打招呼”“新任务”等空泛词；
        3. 只输出标题纯文本，不要任何引号、书名号、句号、序号或解释。

        【用户核心需求】
        \(userSnippet)

        【AI 回复】
        \(replySnippet)
        """

        let handle = ActiveRunHandle(agentId: "_auto_titler", roomId: roomId)
        automaticTitles[roomId] = handle
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let roomDir = self.workspace.roomDirectory(for: roomSnapshot)

            // Prefer zero-cost local opencode free model when available so we never burn Neon/GPT quota
            let summarizer: AgentConfig
            if EnvironmentResolver.shared.resolveBinary(for: .opencodeCLI, overridePath: "") != nil {
                summarizer = AgentConfig(
                    id: "_auto_titler",
                    name: "AutoTitler",
                    handle: "titler",
                    roleSummary: "",
                    driver: .opencodeCLI,
                    binaryPath: "",
                    modelId: "opencode/deepseek-v4.1-flash-free",
                    reasoningEffort: "low",
                    apiBaseURL: "",
                    apiKey: "",
                    customCommandTemplate: "",
                    accent: .indigo,
                    canBeOrchestrator: false,
                    isEnabled: true
                )
            } else {
                var light = fallbackAgent
                light.reasoningEffort = "low"
                summarizer = light
            }

            let res = await self.runner.run(
                agent: summarizer,
                prompt: titlePrompt,
                workingDirectory: roomDir,
                sessionId: nil,
                readOnly: true,
                permissionMode: .safe,
                handle: handle,
                onStreamDelta: { _ in },
                onActivity: { _ in }
            )

            await MainActor.run {
                self.recordUsageEntry(roomId: roomId, roomTitle: roomSnapshot.title, agent: summarizer,
                                      resolvedModelId: res.resolvedModel, usage: res.usage,
                                      durationSeconds: res.durationSeconds, purpose: .title)
                if self.automaticTitles[roomId] === handle { self.automaticTitles.removeValue(forKey: roomId) }
            }
            guard res.errorKind == .none, !handle.isCancelled else {
                await MainActor.run { [weak self] in
                    if let self, let rIdx = self.rooms.firstIndex(where: { $0.id == roomId }) {
                        self.rooms[rIdx].hasAutoTitled = false
                    }
                }
                return
            }
            let cleaned = Self.sanitizeGeneratedTitle(res.finalText)
            guard cleaned.count >= 2 else {
                await MainActor.run { [weak self] in
                    if let self, let rIdx = self.rooms.firstIndex(where: { $0.id == roomId }) {
                        self.rooms[rIdx].hasAutoTitled = false
                    }
                }
                return
            }

            await MainActor.run { [weak self] in
                guard let self, let rIdx = self.rooms.firstIndex(where: { $0.id == roomId }) else { return }
                if self.isPlaceholderTitle(cleaned) {
                    self.rooms[rIdx].hasAutoTitled = false
                    return
                }
                self.rooms[rIdx].title = cleaned
                self.rooms[rIdx].hasAutoTitled = true
                var updatedLedger = false
                for uIdx in self.usageEntries.indices where self.usageEntries[uIdx].roomId == roomId {
                    self.usageEntries[uIdx].roomTitle = cleaned
                    updatedLedger = true
                }
                if updatedLedger {
                    self.workspace.saveUsageLedgerAsync(self.usageEntries)
                }
                self.persistImmediatelyAsync()
                self.refreshGalaxyIndexInBackground(roomId: roomId)
            }
        }
    }

    private nonisolated static func sanitizeGeneratedTitle(_ raw: String) -> String {
        let firstLine = raw
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""

        var cleaned = firstLine
        for prefix in ["标题：", "标题:", "任务标题：", "任务标题:", "# ", "## ", "- ", "• "] {
            if cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
        }

        let trimChars = CharacterSet(charactersIn: "\"'“”‘’《》「」【】*`。.!！?？:：;； ")
        cleaned = cleaned.trimmingCharacters(in: trimChars)

        if cleaned.count > 18 {
            cleaned = String(cleaned.prefix(18))
        }
        return cleaned
    }

    // MARK: - Watchdog Management (100% Implicit Overnight Supervisor Loop)

    func confirmWatchdogProposal(_ proposal: PendingWatchdogProposal) {
        guard canModifyData else { return }
        let roomId = proposal.roomId
        guard watchdogProposals[roomId]?.id == proposal.id else { return }
        watchdogProposals.removeValue(forKey: roomId)
        startWatchdog(
            roomId: roomId,
            targetAgentId: proposal.targetAgentId,
            supervisorAgentId: proposal.supervisorAgentId,
            intervalMinutes: proposal.intervalMinutes,
            maxRestarts: proposal.maxRestarts,
            goal: proposal.goal
        )
    }

    func dismissWatchdogProposal() {
        guard let roomId = selectedRoomId else { return }
        watchdogProposals.removeValue(forKey: roomId)
    }

    func startWatchdog(
        roomId: UUID,
        targetAgentId: String,
        supervisorAgentId: String,
        intervalMinutes: Int,
        maxRestarts: Int,
        goal: String,
        localFirst: Bool = true
    ) {
        guard canModifyData else { return }
        guard let idx = rooms.firstIndex(where: { $0.id == roomId }) else { return }
        watchdogChecks[roomId]?.cancel()
        let now = Date()
        let intervalMinutes = WatchdogService.validInterval(intervalMinutes)
        let next = now.addingTimeInterval(TimeInterval(intervalMinutes * 60))
        rooms[idx].watchdog = WatchdogConfig(
            isEnabled: true,
            targetAgentId: targetAgentId,
            supervisorAgentId: supervisorAgentId,
            intervalMinutes: intervalMinutes,
            maxRestarts: max(1, maxRestarts),
            restartsUsed: 0,
            originalGoal: goal,
            lastCheckAt: nil,
            nextCheckAt: next,
            lastVerdict: "等待首次巡检",
            localFirst: localFirst
        )

        let targetName = agents.first(where: { $0.id == targetAgentId })?.name ?? targetAgentId
        let supName = agents.first(where: { $0.id == supervisorAgentId })?.name ?? supervisorAgentId
        rooms[idx].messages.append(ChatMessage(
            senderType: .watchdog,
            agentId: supervisorAgentId,
            senderName: "定时监工 · \(supName)",
            content: "已开启定时监工：每 \(intervalMinutes) 分钟巡检一次 **\(targetName)**（最多自动切断重启 \(maxRestarts) 次）。已锁定防息屏休眠，夜间挂机请保持 Mac 插电不合盖。"
        ))
        persistImmediatelyAsync()

        watchdog.schedule(roomId: roomId, intervalMinutes: intervalMinutes) { [weak self] in
            Task { @MainActor in
                await self?.performWatchdogInspection(roomId: roomId)
            }
        }
    }

    func stopWatchdog(roomId: UUID) {
        watchdog.stop(roomId: roomId)
        watchdogChecks[roomId]?.cancel()
        if let idx = rooms.firstIndex(where: { $0.id == roomId }) {
            rooms[idx].watchdog?.isEnabled = false
            rooms[idx].watchdog?.nextCheckAt = nil
            persistImmediatelyAsync()
        }
    }

    func runWatchdogCheckNow(roomId: UUID) {
        Task {
            await performWatchdogInspection(roomId: roomId, forceModelReview: true)
        }
    }

    private func restoreActiveWatchdogs() {
        for room in rooms {
            if let wd = room.watchdog, wd.isEnabled {
                watchdog.schedule(roomId: room.id, intervalMinutes: wd.intervalMinutes) { [weak self] in
                    Task { @MainActor in
                        await self?.performWatchdogInspection(roomId: room.id)
                    }
                }
            }
        }
    }

    private func performWatchdogInspection(roomId: UUID, forceModelReview: Bool = false) async {
        guard canModifyData else { return }
        guard watchdogChecks[roomId] == nil,
              let idx = rooms.firstIndex(where: { $0.id == roomId }),
              let wd = rooms[idx].watchdog,
              wd.isEnabled,
              let target = agents.first(where: { $0.id == wd.targetAgentId }),
              let supervisor = agents.first(where: { $0.id == wd.supervisorAgentId }) else { return }

        let checkHandle = ActiveRunHandle(agentId: supervisor.id, roomId: roomId)
        watchdogChecks[roomId] = checkHandle
        updateOccupiedRooms()
        defer {
            if watchdogChecks[roomId] === checkHandle {
                watchdogChecks.removeValue(forKey: roomId)
                updateOccupiedRooms()
            }
        }
        let now = Date()
        rooms[idx].watchdog?.lastCheckAt = now
        rooms[idx].watchdog?.nextCheckAt = now.addingTimeInterval(TimeInterval(WatchdogService.validInterval(wd.intervalMinutes) * 60))

        // If target is currently rate-limited, don't falsely treat it as stuck!
        if case .rateLimited(let retryAt, let detail) = runtimeByRoom[roomId]?[target.id],
           retryAt.map({ $0 > now }) ?? true {
            rooms[idx].messages.append(ChatMessage(
                senderType: .watchdog,
                agentId: supervisor.id,
                senderName: "定时监工 · \(supervisor.name)",
                content: "本次巡检发现 \(target.name) 处于限流/配额等待状态（非死循环），已跳过强制切断：\(detail)"
            ))
            persistImmediatelyAsync()
            return
        }

        let handleKey = "\(roomId.uuidString)-\(target.id)"
        let liveHandle = activeHandles[handleKey]
        if wd.localFirst == true, !forceModelReview {
            let summary: String?
            if let liveHandle {
                let telemetry = liveHandle.telemetrySnapshot()
                summary = telemetry.idleSeconds < 90 && !liveHandle.isCancelled ? "目标近期有输出或活动。" : nil
            } else {
                summary = "当前无活跃运行。"
            }
            if let summary {
                rooms[idx].watchdog?.lastVerdict = summary
                rooms[idx].messages.append(ChatMessage(senderType: .watchdog, agentId: supervisor.id,
                                                        senderName: "定时监工 · \(supervisor.name)", content: summary))
                persistImmediatelyAsync()
                return
            }
        }

        // Activate implicit Dynamic Island review pill during Watchdog inspection
        let reviewState = ActiveReviewState(
            roomId: roomId,
            kind: .watchdogCheckup,
            supervisorAgentId: supervisor.id,
            supervisorName: supervisor.name,
            targetAgentId: target.id,
            targetName: target.name,
            accent: supervisor.accent,
            stageLabel: "正在巡检运行状态与文件改动"
        )
        reviewsByRoom[roomId] = reviewState
        defer { if reviewsByRoom[roomId]?.id == reviewState.id { reviewsByRoom.removeValue(forKey: roomId) } }

        let roomSnapshot = rooms[idx]
        let roomDir = await workspace.ensureRoomReady(for: roomSnapshot, agents: agents)
        let visibleFiles = await workspace.listVisibleFilesAsync(in: roomSnapshot)
        let recentTargetMsgs = roomSnapshot.messages.filter { $0.agentId == target.id }.suffix(2).map(\.content).joined(separator: "\n---\n")

        var telemetryText = ""
        let inspectedProgressVersion = liveHandle?.progressVersion
        if let lh = liveHandle {
            let snap = lh.telemetrySnapshot()
            telemetryText = """
            目标状态：正在运行中
            已持续运行：\(snap.elapsedSeconds) 秒
            距上次有输出：\(snap.idleSeconds) 秒
            最近活动记录：
            \(snap.activities.suffix(12).joined(separator: "\n"))
            最近输出尾部：
            \(String(snap.outputTail.suffix(1200)))
            错误输出尾部：
            \(String(snap.stderrTail.suffix(500)))
            """
        } else {
            telemetryText = """
            目标状态：当前无活跃运行进程（已结束或空闲）
            最近一次回复摘录：
            \(String(recentTargetMsgs.suffix(1200)))
            """
        }

        let checkupPrompt = """
        你是 GlassCrew 的定时监工（\(supervisor.name)），现在对同事「\(target.name)」做例行健康巡检。
        原始任务目标：\(wd.originalGoal)
        当前共享目录文件：\(visibleFiles.isEmpty ? "（暂无）" : visibleFiles.prefix(25).joined(separator: ", "))

        实时体检数据：
        \(telemetryText)

        严格按以下格式回复：
        - 进展正常或已完成：
          STATUS: HEALTHY
          SUMMARY: 一句话中文汇报当前进展
        - 明显陷入死循环、长时间无输出卡死或反复同一报错：
          STATUS: STUCK
          SUMMARY: 一句话说明卡在哪里
          CORRECTION: 给 \(target.name) 全新重跑的可执行纠偏指令
        """

        let res = await runner.run(
            agent: supervisor,
            prompt: checkupPrompt,
            workingDirectory: roomDir,
            sessionId: nil, // One-shot clean checkup, keeps supervisor session clean
            readOnly: true,
            handle: checkHandle,
            onStreamDelta: { _ in },
            onActivity: { _ in }
        )

        recordUsageEntry(roomId: roomId, roomTitle: roomSnapshot.title, agent: supervisor,
                         resolvedModelId: res.resolvedModel, usage: res.usage,
                         durationSeconds: res.durationSeconds, purpose: .watchdog)
        guard !checkHandle.isCancelled, let rIdx = rooms.firstIndex(where: { $0.id == roomId }),
              rooms[rIdx].watchdog?.isEnabled == true,
              rooms[rIdx].watchdog?.targetAgentId == target.id,
              rooms[rIdx].watchdog?.supervisorAgentId == supervisor.id else { return }

        if res.errorKind != .none {
            rooms[rIdx].messages.append(ChatMessage(
                senderType: .watchdog,
                agentId: supervisor.id,
                senderName: "定时监工 · \(supervisor.name)",
                content: "本次巡检调用 \(supervisor.name) 失败（\(res.errorMessage ?? "未知错误")），等待下一周期重试。"
            ))
            persistImmediatelyAsync()
            return
        }

        guard let verdict = WatchdogService.parseVerdict(res.finalText) else {
            rooms[rIdx].watchdog?.lastVerdict = "巡检结论格式无法确认"
            persistImmediatelyAsync()
            return
        }
        rooms[rIdx].watchdog?.lastVerdict = verdict.summary

        if !verdict.isStuck {
            rooms[rIdx].messages.append(ChatMessage(
                senderType: .watchdog,
                agentId: supervisor.id,
                senderName: "定时监工 · \(supervisor.name)",
                content: "✅ 巡检正常：\(verdict.summary)"
            ))
            persistImmediatelyAsync()
            return
        }

        guard let liveHandle, let inspectedProgressVersion, activeHandles[handleKey] === liveHandle,
              liveHandle.cancelIfNoProgress(since: inspectedProgressVersion, byWatchdog: true) else {
            rooms[rIdx].messages.append(ChatMessage(senderType: .watchdog, agentId: supervisor.id,
                                                    senderName: "定时监工 · \(supervisor.name)",
                                                    content: "巡检结果已过期，运行已更换或出现新进展。"))
            persistImmediatelyAsync()
            return
        }
        let used = rooms[rIdx].watchdog?.restartsUsed ?? 0
        let maxR = rooms[rIdx].watchdog?.maxRestarts ?? 3
        let latestIdx = rIdx

        if used >= maxR {
            stopWatchdog(roomId: roomId)
            rooms[latestIdx].messages.append(ChatMessage(
                senderType: .watchdog,
                agentId: supervisor.id,
                senderName: "定时监工 · \(supervisor.name)",
                content: "🛑 发现 \(target.name) 再次异常（\(verdict.summary)），已达到自动重启上限（\(maxR) 次）。已切断进程并停止挂机，等你查看。"
            ))
            persistImmediatelyAsync()
            return
        }

        rooms[latestIdx].watchdog?.restartsUsed = used + 1
        // Clear target's old poisoned session so restart starts fresh!
        rooms[latestIdx].agentSessions.removeValue(forKey: target.id)

        rooms[latestIdx].messages.append(ChatMessage(
            senderType: .watchdog,
            agentId: supervisor.id,
            senderName: "定时监工 · \(supervisor.name)",
            content: "⚠️ 检测到 \(target.name) 疑似死循环/卡滞：\(verdict.summary)\n正在停止旧进程，文件核对完成后以新会话重跑（第 \(used + 1)/\(maxR) 次自动重启）。\n纠偏方向：\(verdict.correction)"
        ))
        persistImmediatelyAsync()

        let restartPrompt = """
        [定时监工切断重启 · 全新干净上下文]
        上一轮执行疑似陷入死循环或停滞，已由 \(supervisor.name) 切断。请先查看当前共享目录里已有的有效文件，不要重复弯路，按以下目标与纠偏建议推进：

        【原始目标】
        \(wd.originalGoal)

        【监工 \(supervisor.name) 纠偏建议】
        \(verdict.correction)
        """

        enqueueRoomJob(roomId) { [self] chain in
            guard rooms.first(where: { $0.id == roomId })?.watchdog?.isEnabled == true else { return }
            await executeTurn(roomId: roomId, agent: target, instruction: restartPrompt,
                              isRelay: true, forceNewSession: true, reviewState: nil, chain: chain,
                              usagePurpose: .watchdogRestart)
        }
    }

    // MARK: - Lean Structured Context Packets (Multi-CLI Best Practice)

    private func reviewFileChanges(for subject: ChatMessage?, in room: TaskRoom) async -> [ReviewFileChange]? {
        guard let subject else { return nil }
        if let changes = subject.workspaceChanges { return changes }
        // Older releases stored file cards, which exclude deletes. Only trust a Git preview tied to this reply.
        if room.checkpointTurns?.values.contains(where: { $0.replyID == subject.id }) == true,
           let preview = try? await workspace.previewLastRoundUndoAsync(in: room),
           checkpointTurn(preview, in: room)?.replyID == subject.id {
            return preview.changes.map(ReviewFileChange.init)
        }
        guard !subject.fileCards.isEmpty else { return nil }
        return subject.fileCards.map { ReviewFileChange(path: $0.relativePath, kind: .recorded) }
    }

    private func buildLeanPrompt(
        for agent: AgentConfig,
        room: TaskRoom,
        instruction: String,
        context: PromptContext,
        previousContext: DeliveredContext?,
        globalMemory: String,
        recalledHistory: String?,
        isOrchestrator: Bool,
        hasExistingSession: Bool,
        queuedRequestIndex: Int?,
        includeRequestInHistory: Bool,
        reviewPrompt: String?
    ) -> String {
        var recent: [ChatMessage] = []
        for index in room.messages.indices.reversed() {
            let message = room.messages[index]
            guard message.senderType != .system, !message.isStreaming else { continue }
            if hasExistingSession {
                if let previousContext {
                    if message.id == previousContext.responseID { break }
                } else if message.senderType == .agent, message.agentId == agent.id, !message.isError {
                    break
                }
            }
            if message.senderType == .user, let queuedRequestIndex {
                guard index < queuedRequestIndex || (includeRequestInHistory && index == queuedRequestIndex) else { continue }
            }
            recent.append(message)
            if recent.count == 4 { break }
        }
        let history = recent.reversed()
            .map { "[\($0.senderName)]: \(compactSnippet($0.content, maxLen: hasExistingSession ? 280 : 320))" }
            .joined(separator: "\n")
        let shouldVerifyReview = reviewPrompt == nil && recent.contains { $0.reviewReceipt != nil }
        let reviewHandoff = "前一轮审阅意见是待核验的线索。对照原文件和实际证据再决定取舍；证据不足的意见暂不采纳。"

        if hasExistingSession {
            var parts: [String] = []
            if previousContext?.values.files != context.files {
                parts.append("[工作区文件更新] \(context.files)")
            }
            if previousContext == nil || previousContext?.values.brief != context.brief {
                parts.append("[任务简报更新 notes/BRIEF.md]\n\(context.brief ?? "（当前没有任务简报）")")
            }
            if previousContext == nil || previousContext?.values.todo != context.todo {
                parts.append("[当前任务进度板 notes/TODO.md]\n\(context.todo ?? "（当前没有任务进度板）")")
            }
            if let recalled = recalledHistory, !recalled.isEmpty {
                parts.append("[银河记忆库自动召回的相关历史线索]\n\(recalled)")
            }
            if !history.isEmpty {
                parts.append("[自你上次发言后的增量消息]\n\(history)")
            }
            if let reviewPrompt { parts.append(reviewPrompt) }
            if shouldVerifyReview { parts.append(reviewHandoff) }
            parts.append("[本轮指令]\n\(instruction)")
            return parts.joined(separator: "\n\n")
        }

        // Fresh session: structured brief + compact recent context (full AGENTS.md is also in cwd)
        let roster = members(in: room).map { "@\($0.handle)(\($0.name))" }.joined(separator: "、")
        let roleNote: String
        if reviewPrompt != nil {
            roleNote = "你是本群的审阅者「\(agent.name)」（@\(agent.handle)）。"
        } else if isOrchestrator {
            roleNote = "你是本群总控「\(agent.name)」（@\(agent.handle)）。单回合直接完成本步读改与落盘，严禁只发“收到/我先看看”；仅需同事接手时末行写 [[NEXT: @handle | 任务与文件]]，若是收尾步直接向用户交付、勿再回传。仅 ≥2 步协作任务在末尾附 [[TODO]]...[done/doing/todo] 步骤 | @handle...[[/TODO]]。"
        } else {
            roleNote = "你是成员「\(agent.name)」（@\(agent.handle)），专长：\(agent.roleSummary)。单回合直接完成读文件、落盘修改与核对，严禁空口预告；群聊简报结论与文件名；仅需下一位接手时末行写 [[NEXT: @handle | 说明]]，收尾完成直接向用户汇报、严禁再回传总控。"
        }

        var sections: [String] = [
            roleNote,
            "成员：\(roster) ｜ 共享文件：\(context.files)"
        ]
        if let brief = context.brief {
            sections.append("【任务简报 notes/BRIEF.md】\n\(brief)")
        }
        if let todo = context.todo {
            sections.append("【当前任务进度板 notes/TODO.md】\n\(todo)")
        }
        let trimmedMem = globalMemory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedMem.isEmpty {
            sections.append("【全局记忆】\n\(String(trimmedMem.prefix(800)))")
        }
        if let recalled = recalledHistory, !recalled.isEmpty {
            sections.append("【银河记忆库召回的历史线索】\n\(recalled)")
        }
        if !history.isEmpty {
            sections.append("【近期摘要】\n\(history)")
        }
        if let reviewPrompt { sections.append(reviewPrompt) }
        if shouldVerifyReview { sections.append(reviewHandoff) }
        sections.append("【本轮任务】\n\(instruction)")
        return sections.joined(separator: "\n\n")
    }

    private func compactSnippet(_ text: String, maxLen: Int) -> String {
        var snippet = ""
        var count = 0
        var needsSpace = false
        for character in text {
            if character.isWhitespace {
                needsSpace = count > 0
                continue
            }
            if needsSpace, count < maxLen {
                snippet.append(" ")
                count += 1
            }
            if count == maxLen { return snippet + "…" }
            snippet.append(character)
            count += 1
            needsSpace = false
        }
        return snippet
    }

    private func parseMentionedAgents(in text: String) -> [AgentConfig] {
        var found: [AgentConfig] = []
        let nsText = text as NSString
        guard let regex = try? NSRegularExpression(pattern: #"@([A-Za-z0-9_\-\u4e00-\u9fa5]+)"#) else { return [] }
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        for m in matches {
            let token = nsText.substring(with: m.range(at: 1)).lowercased()
            if token == "all" || token == "全体" || token == "所有人" {
                return currentRoomMembers
            }
            if let agent = findAgent(byHandle: token), !found.contains(where: { $0.id == agent.id }) {
                found.append(agent)
            }
        }
        return found
    }

    func findAgent(byHandle raw: String) -> AgentConfig? {
        findAgent(byHandle: raw, in: agents)
    }

    private func findAgent(byHandle raw: String, in candidates: [AgentConfig]) -> AgentConfig? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "@", with: "")
            .lowercased()
        return candidates.first(where: {
            $0.isEnabled && (
                $0.handle.lowercased() == clean ||
                $0.id.lowercased() == clean ||
                $0.name.lowercased().replacingOccurrences(of: " ", with: "") == clean
            )
        })
    }

    private func parseTodoBlock(from text: String) -> (String, [TaskTodoItem]?) {
        let pattern = #"(?:```[a-zA-Z]*\s*\n)?\[\[TODO\]\](.*?)\[\[/TODO\]\](?:\s*\n```)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else {
            return (text, nil)
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard let last = matches.last else {
            return (text, nil)
        }
        let inner = nsText.substring(with: last.range(at: 1))
        let parsed = WorkspaceManager.parseTodoLines(from: inner)
        var stripped = text
        for m in matches.reversed() {
            stripped = (stripped as NSString).replacingCharacters(in: m.range, with: "")
        }
        return (stripped, parsed.isEmpty ? nil : parsed)
    }

    private func parseRelayDirective(from text: String) -> (String, RelayDirective?) {
        let pattern = #"^\[\[NEXT\s*[:：]\s*@?([A-Za-z0-9_\-\u4e00-\u9fa5]+)\s*[|｜]\s*(.+?)\]\]$"#
        guard let control = trailingControlLine(in: text), let regex = try? NSRegularExpression(pattern: pattern) else {
            return (text, nil)
        }
        let line = control.text as NSString
        guard let marker = regex.firstMatch(in: control.text, range: NSRange(location: 0, length: line.length)) else {
            return (text, nil)
        }
        let handle = line.substring(with: marker.range(at: 1))
        let instruction = line.substring(with: marker.range(at: 2)).trimmingCharacters(in: .whitespaces)
        guard !instruction.isEmpty else { return (text, nil) }
        return (String(text[..<control.start]), RelayDirective(targetHandle: handle, instruction: instruction))
    }

    private func trailingControlLine(in text: String) -> (text: String, start: String.Index)? {
        guard let finalCharacter = text.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let end = text.index(after: finalCharacter)
        let start = text[..<end].lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        let line = text[start..<end]
        let indent = line.prefix(while: { $0 == " " || $0 == "\t" })
        guard indent.count < 4, !indent.contains("\t"), line.dropFirst(indent.count).hasPrefix("[[") else { return nil }

        var openFence: (marker: Character, count: Int)?
        for row in text[..<start].split(whereSeparator: \.isNewline) {
            let trimmed = row.drop(while: { $0 == " " })
            guard let marker = trimmed.first, marker == "\u{0060}" || marker == "~" else { continue }
            let count = trimmed.prefix(while: { $0 == marker }).count
            guard count >= 3 else { continue }
            if let fence = openFence {
                if marker == fence.marker, count >= fence.count, trimmed.dropFirst(count).allSatisfy(\.isWhitespace) {
                    openFence = nil
                }
            } else if row.count - trimmed.count < 4 {
                openFence = (marker, count)
            }
        }
        guard openFence == nil else { return nil }
        return (String(line.dropFirst(indent.count)), start)
    }

    func showToast(_ text: String) {
        toastMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [weak self] in
            if self?.toastMessage == text {
                self?.toastMessage = nil
            }
        }
    }
}
