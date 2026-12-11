import Foundation
import SwiftUI
import AppKit
import CryptoKit

@MainActor
public final class OrchestratorStore: ObservableObject {
    @Published public internal(set) var isLoadingData = true
    @Published public internal(set) var storageReadOnlyError: String? = nil
    @Published public internal(set) var storageWriteError: String?
    @Published public internal(set) var usageWriteError: String?
    private var usageReadError: String?

    public var canModifyData: Bool { storageReadOnlyError == nil && storageWriteError == nil && !isQuitting }
    @Published public var agents: [AgentConfig] = []
    @Published public var defaultCrewIds: [String] = []
    // The persisted name is retained for compatibility; this preference applies to new rooms.
    @Published var activeOrchestratorId: String = "neon"
    @Published public var permissionMode: ExecutionPermissionMode = .auto
    @Published public var maxAutoHops: Int = 3
    @Published public var rooms: [TaskRoom] = [] {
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
    @Published public var galaxySnapshot: GalaxySnapshot = GalaxySnapshot(nodes: [], edges: [], clusters: [], indexedAt: .distantPast)
    @Published public var selectedRoomId: UUID? {
        didSet {
            if selectedRoomId != oldValue {
                refreshCanUndoForCurrentRoom()
            }
        }
    }

    @Published var runtimeByRoom: [UUID: [String: AgentRuntimeState]] = [:]
    public var runtimeStates: [String: AgentRuntimeState] { selectedRoomId.flatMap { runtimeByRoom[$0] } ?? [:] }
    @Published var modelCatalogs: [DriverType: DriverModelCatalog] = [:]
    var modelCatalogRequests: [DriverType: UUID] = [:]
    var pendingModelCatalogs: [DriverType: (request: UUID, catalog: DriverModelCatalog)] = [:]
    @Published public var usageEntries: [UsageLedgerEntry] = []
    public struct CheckpointPreview: Equatable {
        public let roomID: UUID
        public let files: WorkspaceHistory.UndoPreview
    }
    enum UndoState { case queued, applying }
    @Published var checkpointPreview: CheckpointPreview?
    @Published public internal(set) var isLoadingCheckpointPreview = false
    @Published var undoStates: [UUID: UndoState] = [:]
    var isSavingCheckpoint = false
    public var currentCheckpointPreview: CheckpointPreview? {
        checkpointPreview?.roomID == currentRoom?.id ? checkpointPreview : nil
    }
    public var canUndoCurrentRoom: Bool { currentCheckpointPreview != nil }
    public var isUndoingInCurrentRoom: Bool {
        currentRoom.map { undoStates[$0.id] != nil } ?? false
    }
    @Published var reviewsByRoom: [UUID: ActiveReviewState] = [:]
    @Published private var compressingRoomIDs: Set<UUID> = []
    public var isCompressingContext: Bool { selectedRoomId.map(compressingRoomIDs.contains) ?? false }
    @Published var watchdogProposals: [UUID: PendingWatchdogProposal] = [:]
    public var pendingWatchdogProposal: PendingWatchdogProposal? {
        selectedRoomId.flatMap { watchdogProposals[$0] }
    }
    @Published public var toastMessage: String?

    let workspace: WorkspaceManager
    let galaxy: GalaxyRAGEngine
    let runner: any AgentTurnRunning
    let watchdog = WatchdogService()
    var activeHandles: [String: ActiveRunHandle] = [:] // key = "\(roomId)-\(agentId)"
    var deliveredContext: [ConversationKey: PromptContextBuilder.Delivery] = [:]
    var invalidatedSessionRuns: Set<ObjectIdentifier> = []
    var automaticRelayFailures: [ConversationKey: AutomaticRelayFailures] = [:]
    @Published private var occupiedRooms: Set<UUID> = []
    var roomJobs: [RoomJob] = []
    var runningJobs: [UUID: RoomJob] = [:]
    var watchdogChecks: [UUID: ActiveRunHandle] = [:]
    var automaticTitles: [UUID: ActiveRunHandle] = [:]
    private var workspaceMonitor: WorkspaceChangeMonitor?
    var configurationRevisions: [String: Int] = [:]
    var liveMessages: [UUID: LiveChatMessage] = [:]

    final class RunChain {
        let maxHops: Int
        let userMessageID: UUID?
        let userMessageIndex: Int?
        var hops = 0
        var cancelled = false
        var visitedAgentIds: Set<String> = []

        init(maxHops: Int, userMessageID: UUID?, userMessageIndex: Int?) {
            self.maxHops = maxHops
            self.userMessageID = userMessageID
            self.userMessageIndex = userMessageIndex
        }

        func locateUserMessage(in messages: [ChatMessage]) -> Int? {
            guard let userMessageID else { return nil }
            if let userMessageIndex, messages.indices.contains(userMessageIndex), messages[userMessageIndex].id == userMessageID {
                return userMessageIndex
            }
            return messages.lastIndex { $0.id == userMessageID }
        }
    }

    struct ConversationKey: Hashable {
        let roomID: UUID
        let agentID: String
    }

    struct RoomJob {
        let roomId: UUID
        let chain: RunChain
        let canStop: Bool
        let run: @MainActor (RunChain) async -> Void
    }

    func enqueueRoomJob(_ roomId: UUID, canStop: Bool = true, userMessageID: UUID? = nil,
                                _ work: @escaping @MainActor (RunChain) async -> Void) {
        guard canModifyData, let room = rooms.first(where: { $0.id == roomId }) else { return }
        let chain = RunChain(maxHops: maxAutoHops, userMessageID: userMessageID,
                             userMessageIndex: userMessageID.flatMap { id in room.messages.lastIndex { $0.id == id } })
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

    func updateOccupiedRooms() {
        let busy = Set(runningJobs.values.filter(\.canStop).map(\.roomId))
            .union(roomJobs.filter(\.canStop).map(\.roomId)).union(watchdogChecks.keys)
        if occupiedRooms != busy { occupiedRooms = busy }
    }

    func setRuntime(_ value: AgentRuntimeState, agentId: String, roomId: UUID) {
        guard rooms.contains(where: { $0.id == roomId }), runtimeByRoom[roomId]?[agentId] != value else { return }
        runtimeByRoom[roomId, default: [:]][agentId] = value
    }

    public func liveMessage(for id: UUID) -> LiveChatMessage? { liveMessages[id] }
    var persistDebounceTask: Task<Void, Never>?
    var undoCheckTask: Task<Void, Never>?
    private var isQuitting = false

    public convenience init() {
        self.init(workspace: .shared, galaxy: .shared)
    }

    init(workspace: WorkspaceManager, galaxy: GalaxyRAGEngine? = nil, runner: any AgentTurnRunning = CLIRunner.shared,
         skipAutomaticDiscovery: Bool = ProcessInfo.processInfo.environment["CRACKCREW_SKIP_AUTOMATIC_DISCOVERY"] == "1") {
        self.workspace = workspace
        self.galaxy = galaxy ?? GalaxyRAGEngine(workspace: workspace)
        self.runner = runner
        if !skipAutomaticDiscovery { EnvironmentResolver.shared.warmUpAsync() }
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
            if !skipAutomaticDiscovery {
                refreshModelCatalogsInBackground()
            }
        }
    }

    public var currentRoom: TaskRoom? {
        guard let id = selectedRoomId else { return rooms.first }
        return rooms.first(where: { $0.id == id })
    }

    var currentRoomIndex: Int? {
        guard let id = selectedRoomId else { return nil }
        return rooms.firstIndex(where: { $0.id == id })
    }

    public var activeOrchestrator: AgentConfig? {
        orchestrator(in: currentRoom)
    }

    func orchestrator(in room: TaskRoom?) -> AgentConfig? {
        let roomCrew = members(in: room)
        let preferredID = room?.orchestratorId ?? activeOrchestratorId
        return roomCrew.first(where: { $0.id == preferredID }) ?? roomCrew.first
    }

    @discardableResult
    func pinRoomOrchestrator(at index: Int) -> Bool {
        let room = rooms[index]
        let leaderID = orchestrator(in: room)?.id
        guard room.orchestratorId != leaderID else { return false }
        if let leaderID, let memberIDs = room.memberIds, !memberIDs.contains(leaderID) {
            // When every explicit member is unavailable, keep the replacement in the roster when they return.
            rooms[index].memberIds = memberIDs + [leaderID]
        }
        rooms[index].orchestratorId = leaderID
        return true
    }

    func replaceUnavailableRoomOrchestrator(_ agentID: String) {
        for index in rooms.indices where rooms[index].orchestratorId == agentID {
            pinRoomOrchestrator(at: index)
        }
    }

    func pinUnassignedRoomOrchestrators() {
        for index in rooms.indices where rooms[index].orchestratorId == nil {
            pinRoomOrchestrator(at: index)
        }
    }

    /// Returns the active AI members in the currently selected room (per-room group roster).
    public var currentRoomMembers: [AgentConfig] {
        members(in: currentRoom)
    }

    public func members(in room: TaskRoom?) -> [AgentConfig] {
        let enabled = agents.filter(\.isEnabled)
        if let ids = room?.memberIds, !ids.isEmpty {
            let filtered = ids.compactMap { id in enabled.first(where: { $0.id == id }) }
            if !filtered.isEmpty { return filtered }
        }
        let primary = enabled.filter { !$0.isFreePoolAgent }
        return primary.isEmpty ? enabled : primary
    }

    public func nonMembers(in room: TaskRoom?) -> [AgentConfig] {
        let inRoomIds = Set(members(in: room).map(\.id))
        return agents.filter { $0.isEnabled && !inRoomIds.contains($0.id) }
    }

    public func addMember(_ agentId: String, to roomId: UUID) {
        guard canModifyData else { return }
        guard let idx = rooms.firstIndex(where: { $0.id == roomId }),
              let agent = agents.first(where: { $0.id == agentId && $0.isEnabled }) else { return }
        var currentIds = members(in: rooms[idx]).map(\.id)
        guard !currentIds.contains(agentId) else { return }
        currentIds.append(agentId)
        rooms[idx].memberIds = currentIds
        pinRoomOrchestrator(at: idx)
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

    public func removeMember(_ agentId: String, from roomId: UUID) {
        guard canModifyData else { return }
        guard let idx = rooms.firstIndex(where: { $0.id == roomId }),
              let agent = agents.first(where: { $0.id == agentId }) else { return }
        var currentIds = members(in: rooms[idx]).map(\.id)
        guard currentIds.contains(agentId) else { return }
        guard currentIds.count > 1 else {
            showToast("每个任务群至少保留一位成员")
            return
        }
        currentIds.removeAll(where: { $0 == agentId })
        clearRoomSession(for: agentId, at: idx)
        rooms[idx].memberIds = currentIds
        pinRoomOrchestrator(at: idx)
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

    public func toggleDefaultCrewMember(_ agentId: String) {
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

    public var anyAgentBusyInCurrentRoom: Bool {
        guard let room = currentRoom else { return false }
        return isRoomBusy(room.id)
    }

    public func isRoomBusy(_ roomId: UUID) -> Bool {
        if occupiedRooms.contains(roomId) || compressingRoomIDs.contains(roomId) {
            return true
        }
        return runtimeByRoom[roomId]?.values.contains(where: \.isBusy) == true
    }

    /// Implicit review state scoped to the currently selected room (nil when idle).
    public var currentRoomActiveReview: ActiveReviewState? {
        selectedRoomId.flatMap { reviewsByRoom[$0] }
    }

    private var contextMetricsCache: (id: UUID, metrics: RoomContextMetrics)?

    private static func hasSameMessages(_ earlier: [ChatMessage], _ current: [ChatMessage]) -> Bool {
        guard earlier.count == current.count else { return false }
        return earlier.withUnsafeBufferPointer { before in
            current.withUnsafeBufferPointer { after in before.baseAddress == after.baseAddress }
        }
    }

    public var currentRoomContextMetrics: RoomContextMetrics {
        guard let room = currentRoom else {
            return RoomContextMetrics(estimatedTokens: 0, activeMessageCount: 0)
        }
        if let cached = contextMetricsCache, cached.id == room.id { return cached.metrics }
        let startIdx = max(0, min(room.compressedUpToCount ?? 0, room.messages.count))
        var estimated = 0
        var messageCount = 0
        for msg in room.messages[startIdx...] where msg.senderType.isConversationContent {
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
            var migratedOrchestrator = false
            for roomIndex in rooms.indices {
                if pinRoomOrchestrator(at: roomIndex) { migratedOrchestrator = true }
            }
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
            if mergedAnyFree || interrupted || migratedOrchestrator {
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

    func makePersistedSnapshot() -> PersistedAppState {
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

    public func selectPermissionMode(_ mode: ExecutionPermissionMode) {
        guard canModifyData else { return }
        guard permissionMode != mode else { return }
        permissionMode = mode
        scheduleDebouncedPersist(delayMs: 120)
        showToast("已切换权限档位：\(mode.shortTitle)（\(mode.badgeSubtitle)）")
    }

    /// Total tokens consumed today (for the quiet sidebar badge next to "用量统计").
    public var todayTotalTokens: Int {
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

    public func clearUsageLedger() {
        guard canModifyData else { return }
        usageEntries.removeAll()
        workspace.saveUsageLedgerAsync([])
        showToast("已清空用量统计记录")
    }

    func clearRoomSession(for agentID: String, at index: Int, invalidatingActiveRun: Bool = true) {
        let roomID = rooms[index].id
        let key = ConversationKey(roomID: roomID, agentID: agentID)
        if invalidatingActiveRun, let handle = activeHandles["\(roomID.uuidString)-\(agentID)"] {
            invalidatedSessionRuns.insert(ObjectIdentifier(handle))
        }
        deliveredContext.removeValue(forKey: key)
        if rooms[index].sessionBindings?[agentID] != nil || rooms[index].agentSessions[agentID] != nil {
            rooms[index].clearSession(for: agentID)
        }
    }

    func clearWorkspaceDedupCache(forAgentId agentId: String) {
        for key in deliveredContext.keys where key.agentID == agentId {
            deliveredContext.removeValue(forKey: key)
        }
    }

    func clearWorkspaceDedupCache(forRoomId roomId: UUID) {
        for key in deliveredContext.keys where key.roomID == roomId {
            deliveredContext.removeValue(forKey: key)
        }
    }

    // MARK: - Implicit Floating Todo Board Actions

    func queueTodoMirror(_ todos: [TaskTodoItem]?, room: TaskRoom) {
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

    public func toggleTodoItemStatus(_ itemId: UUID, in roomId: UUID) {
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

    public func dispatchTodoItem(_ item: TaskTodoItem, in roomId: UUID) {
        guard canModifyData else { return }
        guard selectedRoomId == roomId, let rIdx = rooms.firstIndex(where: { $0.id == roomId }),
              var list = rooms[rIdx].todos, let tIdx = list.firstIndex(where: { $0.id == item.id }),
              let target = list[tIdx].assigneeHandle.flatMap(findAgent(byHandle:)) ?? orchestrator(in: rooms[rIdx]) else { return }
        list[tIdx].status = .inProgress
        rooms[rIdx].todos = list
        queueTodoMirror(list, room: rooms[rIdx])
        sendUserMessage("@\(target.handle) 请执行当前任务进度板中的这一步：\(list[tIdx].title)",
                        todoAssignment: (item.id, target))
    }

    public func dismissRoomTodos(in roomId: UUID) {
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

    @Published public internal(set) var isGalaxyRefreshing = false
    private var pendingGalaxyRooms: Set<UUID> = []
    private var pendingGalaxyPaths: Set<String> = []
    private var pendingGalaxyFullRefresh = false
    private var pendingGalaxyForcedRead = false

    public func refreshGalaxyIndexInBackground(roomId: UUID? = nil, invalidating paths: Set<String> = [],
                                         forceFileRefresh: Bool = false) {
        guard storageReadOnlyError == nil else { return }
        pendingGalaxyPaths.formUnion(paths)
        pendingGalaxyForcedRead = pendingGalaxyForcedRead || forceFileRefresh
        if let roomId { pendingGalaxyRooms.insert(roomId) }
        else { pendingGalaxyFullRefresh = true }
        guard !isGalaxyRefreshing else { return }
        isGalaxyRefreshing = true
        Task {
            let engine = galaxy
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

    /// Non-blocking persistence (serialized on WorkspaceManager's background I/O queue).
    public func persist() {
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

    func persistImmediatelyAsync() {
        guard storageReadOnlyError == nil, !isSavingCheckpoint else { return }
        persistDebounceTask?.cancel()
        workspace.saveStateAsync(makePersistedSnapshot())
    }

    public func updateStorageStatus(_ notice: WorkspaceManager.StorageNotice) {
        storageWriteError = notice.stateError
        usageWriteError = notice.usageError ?? usageReadError
        if canModifyData { scheduleRoomJobs() }
    }

    @discardableResult
    public func finishSaving() async -> [String] {
        if !isLoadingData { persistImmediatelyAsync() }
        return await workspace.flushPersistence()
    }

    @discardableResult
    public func prepareToQuit() async -> [String] {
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

    public func cancelQuit() {
        isQuitting = false
        if canModifyData { restoreActiveWatchdogs() }
    }

    /// Resolves the latest checkpoint off MainActor and binds it to the originating room.
    // MARK: - Room Management (<5ms Instant Switch & Creation)

    @discardableResult
    public func createNewRoom(title: String = "新任务", seedWelcome: Bool = false, customMemberIds: [String]? = nil) -> TaskRoom {
        // Pure in-memory room creation (<1ms); uses custom picked crew if provided, otherwise default crew (zero friction).
        let folderName = workspace.generateRoomFolderName()
        let baseIds = customMemberIds ?? defaultCrewIds
        let initialIds = baseIds.filter { id in agents.contains(where: { $0.id == id && $0.isEnabled }) }
        let memberIds = initialIds.isEmpty ? agents.filter(\.isEnabled).map(\.id) : initialIds
        let leaderID = memberIds.contains(activeOrchestratorId) ? activeOrchestratorId : memberIds.first
        let room = TaskRoom(title: title, folderName: folderName, memberIds: memberIds, orchestratorId: leaderID)
        guard canModifyData else { return room }
        rooms.insert(room, at: 0)
        selectedRoomId = room.id

        let roomRoster = members(in: room)
        workspace.initializeRoomFolderInBackground(folderName: folderName, agents: roomRoster)
        if galaxySnapshot.indexedAt != .distantPast { refreshGalaxyIndexInBackground(roomId: room.id) }
        scheduleDebouncedPersist(delayMs: 120)
        return room
    }

    public func selectRoom(_ roomId: UUID) {
        guard selectedRoomId != roomId else { return }
        selectedRoomId = roomId
        scheduleDebouncedPersist(delayMs: 200)
    }

    public func deleteRoom(_ room: TaskRoom) {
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
        automaticRelayFailures = automaticRelayFailures.filter { $0.key.roomID != room.id }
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

    public func selectOrchestrator(_ agentId: String, in roomId: UUID? = nil) {
        guard canModifyData, let targetID = roomId ?? currentRoom?.id,
              let index = rooms.firstIndex(where: { $0.id == targetID }),
              members(in: rooms[index]).contains(where: { $0.id == agentId }) else { return }
        guard rooms[index].orchestratorId != agentId || activeOrchestratorId != agentId else { return }
        if let memberIDs = rooms[index].memberIds, !memberIDs.contains(agentId) {
            rooms[index].memberIds = memberIDs + [agentId]
        }
        rooms[index].orchestratorId = agentId
        activeOrchestratorId = agentId
        scheduleDebouncedPersist(delayMs: 200)
    }

    public func openCurrentRoomFolder() {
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

    public func openSharedSkillsFolder() {
        NSWorkspace.shared.open(workspace.sharedSkillsURL)
    }

    public func openWorkspaceRootFolder() {
        NSWorkspace.shared.open(workspace.rootURL)
    }

    /// One-click context compression: asks the active orchestrator to distill key consensus into `notes/BRIEF.md`,
    /// resets stale CLI sessions so future turns run in a crisp, low-token context window.
    public func compressCurrentRoomContext() {
        guard canModifyData else { return }
        guard !isCompressingContext,
              let room = currentRoom,
              orchestrator(in: room) != nil else { return }

        let roomId = room.id
        enqueueRoomJob(roomId) { [self] chain in
            guard let current = rooms.first(where: { $0.id == roomId }),
                  let orchestrator = self.orchestrator(in: current), !chain.cancelled else { return }
            compressingRoomIDs.insert(roomId)
            defer { compressingRoomIDs.remove(roomId) }
            let roomDir = await workspace.ensureRoomReady(for: current, agents: members(in: current))
            let previousBrief = await workspace.readWorkspaceBriefAsync(in: current, limit: nil)
            // Older versions could advance the cursor past messages that were never summarized.
            let verifiedBrief = previousBrief.map(Self.briefDigest) == current.verifiedCompressionBrief && previousBrief != nil
            let start = min(max(0, verifiedBrief ? current.verifiedCompressionThrough ?? 0 : 0), current.messages.count)
            let end = current.messages[start...].firstIndex(where: \.isStreaming) ?? current.messages.endIndex
            let messages = current.messages[start..<end].filter { $0.senderType.isConversationContent }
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
                rooms[idx].clearAllSessions()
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

    public func openFileCard(_ card: FileCardItem) {
        guard let room = currentRoom else { return }
        openRoomRelativePath(card.relativePath, in: room)
    }

    public func openRoomRelativePath(_ relativePath: String, in room: TaskRoom) {
        let directory = workspace.roomDirectory(for: room)
        guard !room.folderName.isEmpty, room.folderName != ".", !room.folderName.contains("/"),
              WorkspaceFileOpenPolicy.relativeTarget(room.folderName, in: workspace.tasksRootURL) != nil,
              let target = WorkspaceFileOpenPolicy.relativeTarget(relativePath, in: directory) else {
            showToast("已阻止打开工作区外路径")
            return
        }
        openWorkspaceFile(target, confinedTo: directory)
    }

    public func openGalaxyFile(at path: String) {
        guard path.hasPrefix("/"), !path.contains("\0"), !path.split(separator: "/").contains("..") else {
            showToast("已阻止打开工作区外路径")
            return
        }
        openWorkspaceFile(URL(fileURLWithPath: path), confinedTo: workspace.rootURL)
    }

    private func openWorkspaceFile(_ target: URL, confinedTo directory: URL) {
        switch WorkspaceFileOpenPolicy.decision(for: target, confinedTo: directory, in: workspace.rootURL) {
        case .open(let url):
            if !NSWorkspace.shared.open(url) {
                showToast("无法打开文件：\(url.lastPathComponent)")
            }
        case .reveal(let url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
            showToast("出于安全考虑，已在访达中定位：\(url.lastPathComponent)")
        case .outsideWorkspace:
            showToast("已阻止打开工作区外路径：\(target.lastPathComponent)")
        case .unavailable:
            showToast("文件不存在或无法验证：\(target.lastPathComponent)")
        }
    }

    public func loadGlobalMemoryForEditing() async throws -> GlobalMemorySnapshot {
        try await workspace.readGlobalMemoryForEditing()
    }

    public func loadSharedSkillNames() async -> [String] {
        await workspace.listSharedSkillNamesAsync()
    }

    public func saveGlobalMemoryAndSync(
        _ text: String, replacing original: GlobalMemorySnapshot
    ) async throws -> GlobalMemorySnapshot {
        guard canModifyData else { throw GlobalMemoryEditError.readOnly }
        let room = currentRoom
        let agentsSnapshot = agents
        let saved = try await workspace.saveGlobalMemory(text, replacing: original)
        if let room {
            let dir = await workspace.ensureRoomReady(for: room, agents: agentsSnapshot)
            await workspace.syncRoomInfrastructureAsync(at: dir, agents: agentsSnapshot)
        }
        refreshGalaxyIndexInBackground()
        showToast("全局记忆已保存并同步全员")
        return saved
    }

    // MARK: - Agent Roster Management (Hot-Plug New AI)

    public func saveAgent(_ requested: AgentConfig) {
        guard canModifyData else { return }
        var config = requested
        let existingIndex = agents.firstIndex(where: { $0.id == config.id })
        if let idx = existingIndex {
            let prev = agents[idx]
            config.userDisabled = prev.isEnabled == config.isEnabled ? prev.userDisabled : !config.isEnabled
            agents[idx] = config
            if prev != config {
                configurationRevisions[config.id, default: 0] += 1
                clearWorkspaceDedupCache(forAgentId: config.id)
                for rIdx in rooms.indices {
                    rooms[rIdx].clearSession(for: config.id)
                }
            }
        } else {
            config.userDisabled = config.isEnabled ? nil : true
            agents.append(config)
            if config.isEnabled && !defaultCrewIds.contains(config.id) {
                defaultCrewIds.append(config.id)
            }
        }
        if !config.isEnabled {
            replaceUnavailableRoomOrchestrator(config.id)
            stopWatchdogsInvolving(agentId: config.id, reason: "成员「\(config.name)」已停用，已停止关联的定时监工。")
        } else {
            pinUnassignedRoomOrchestrators()
        }
        if existingIndex == nil && config.isEnabled, let rIdx = currentRoomIndex {
            var currentIds = members(in: rooms[rIdx]).map(\.id)
            if !currentIds.contains(config.id) {
                currentIds.append(config.id)
                rooms[rIdx].memberIds = currentIds
                pinRoomOrchestrator(at: rIdx)
            }
        }
        if let room = currentRoom {
            syncCurrentRoomRosterAsync(room: room)
        }
        persistImmediatelyAsync()
        showToast("已保存成员：\(config.name)")
    }

    public func deleteAgent(_ agentId: String) {
        guard canModifyData else { return }
        guard agents.count > 1 else {
            showToast("至少保留一位 AI 同事")
            return
        }
        configurationRevisions[agentId, default: 0] += 1
        automaticRelayFailures = automaticRelayFailures.filter { $0.key.agentID != agentId }
        for roomIndex in rooms.indices { clearRoomSession(for: agentId, at: roomIndex) }
        let name = agents.first(where: { $0.id == agentId })?.name ?? agentId
        agents.removeAll(where: { $0.id == agentId })
        replaceUnavailableRoomOrchestrator(agentId)
        stopWatchdogsInvolving(agentId: agentId, reason: "成员「\(name)」已删除，已停止关联的定时监工。")
        if activeOrchestratorId == agentId {
            activeOrchestratorId = orchestrator(in: nil)?.id ?? ""
        }
        persistImmediatelyAsync()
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
