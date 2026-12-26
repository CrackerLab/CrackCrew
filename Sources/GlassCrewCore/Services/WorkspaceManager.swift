import Foundation

/// Provides room paths and coordinates independent persistence, file and checkpoint services.
public final class WorkspaceManager: Sendable {
    public static let shared = WorkspaceManager()
    public static let storageFailure = Notification.Name("CrackCrew.workspace.storageFailure")

    let rootURL: URL
    let tasksRootURL: URL
    let sharedSkillsURL: URL
    let globalMemoryURL: URL

    private let persistence: CrewPersistenceActor
    private let roomWorkspace: RoomWorkspaceActor
    private let history: WorkspaceHistoryActor

    public struct StorageNotice: Sendable {
        public let stateError: String?
        public let usageError: String?
    }

    struct StartupData: Sendable {
        var state: PersistedAppState?
        var usage: [UsageLedgerEntry] = []
        var errors: [String] = []
        var readOnlyReason: String?
    }

    public init(rootOverride: URL? = nil) {
        let fm = FileManager.default
        let process = ProcessInfo.processInfo
        let explicitRoot = rootOverride ?? process.environment["CRACKCREW_DATA_ROOT"]
            .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
        let isolatedRoot = explicitRoot ?? Self.testRoot()
        let home = fm.homeDirectoryForCurrentUser
        let legacyRoot = home.appendingPathComponent("GlassCrew", isDirectory: true)
        let targetRoot = isolatedRoot ?? home.appendingPathComponent("CrackCrew", isDirectory: true)

        if isolatedRoot == nil && fm.fileExists(atPath: legacyRoot.path) && !fm.fileExists(atPath: targetRoot.path) {
            try? fm.moveItem(at: legacyRoot, to: targetRoot)
        }

        rootURL = targetRoot.resolvingSymlinksInPath()
        tasksRootURL = rootURL.appendingPathComponent("Tasks", isDirectory: true)
        sharedSkillsURL = rootURL.appendingPathComponent("Skills", isDirectory: true)
        globalMemoryURL = rootURL.appendingPathComponent("MEMORY.md")
        persistence = CrewPersistenceActor(rootURL: rootURL)
        history = .shared
        roomWorkspace = RoomWorkspaceActor(
            rootURL: rootURL, tasksRootURL: tasksRootURL, sharedSkillsURL: sharedSkillsURL,
            globalMemoryURL: globalMemoryURL, history: history
        )

        try? fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    static func testRoot() -> URL? {
        let process = ProcessInfo.processInfo
        let bundleURL = Bundle.main.bundleURL
        let environment = process.environment
        let arguments = process.arguments
        let underTest = environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
            || bundleURL.pathComponents.contains { $0.hasSuffix(".xctest") }
            || URL(fileURLWithPath: arguments.first ?? "").pathComponents.contains { $0.hasSuffix(".xctest") }
            || arguments.contains("--testing-library")
        guard underTest else { return nil }
        return FileManager.default.temporaryDirectory.appendingPathComponent(
            "crackcrew-test-" + UUID().uuidString, isDirectory: true
        )
    }

    func loadStartupData() async -> StartupData {
        var data = await persistence.loadStartupData()
        if data.readOnlyReason == nil {
            do {
                try await roomWorkspace.prepareProfile()
            } catch {
                data.readOnlyReason = error.localizedDescription
            }
        }
        return data
    }

    func credentialPreview() async throws -> CredentialPreview {
        try await persistence.credentialPreview()
    }

    func updateLegacyCredentials(_ preview: CredentialPreview, restore: Bool) async throws {
        try await persistence.updateLegacyCredentials(preview, restore: restore)
    }

    func saveStateAsync(_ state: PersistedAppState) {
        persistence.scheduleStateSave(state)
    }

    func saveUsageLedgerAsync(_ entries: [UsageLedgerEntry]) {
        persistence.scheduleUsageSave(entries)
    }

    func appendUsageAsync(_ entry: UsageLedgerEntry) {
        persistence.scheduleUsageAppend(entry)
    }

    @discardableResult
    func flushPersistence() async -> [String] {
        await persistence.flushPersistence()
    }

    func flushChatBeforeRunning() async -> Bool {
        await persistence.flushChatBeforeRunning()
    }

    public func readGlobalMemory() -> String {
        RoomWorkspaceActor.readGlobalMemory(at: globalMemoryURL)
    }

    func readGlobalMemoryAsync() async -> String {
        await roomWorkspace.readGlobalMemory()
    }

    func readGlobalMemoryForEditing() async throws -> GlobalMemorySnapshot {
        try await roomWorkspace.readGlobalMemoryForEditing()
    }

    func saveGlobalMemory(_ text: String, replacing original: GlobalMemorySnapshot) async throws -> GlobalMemorySnapshot {
        try await roomWorkspace.saveGlobalMemory(text, replacing: original)
    }

    public func listSharedSkillNames() -> [String] {
        RoomWorkspaceActor.listSharedSkillNames(at: sharedSkillsURL)
    }

    func listSharedSkillNamesAsync() async -> [String] {
        await roomWorkspace.listSharedSkillNames()
    }

    public func roomDirectory(for room: TaskRoom) -> URL {
        tasksRootURL.appendingPathComponent(room.folderName, isDirectory: true)
    }

    static func relativePath(of file: URL, inside directory: URL) -> String? {
        let prefix = directory.path + "/"
        if file.path.hasPrefix(prefix) { return String(file.path.dropFirst(prefix.count)) }
        let resolvedPrefix = directory.resolvingSymlinksInPath().path + "/"
        let resolvedPath = file.resolvingSymlinksInPath().path
        guard resolvedPath.hasPrefix(resolvedPrefix) else { return nil }
        return String(resolvedPath.dropFirst(resolvedPrefix.count))
    }

    /// Pure in-memory folder name generator (<0.1ms, zero I/O).
    func generateRoomFolderName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let shortId = String(UUID().uuidString.prefix(6)).lowercased()
        return "\(stamp)-\(shortId)"
    }

    func initializeRoomFolderInBackground(folderName: String, agents: [AgentConfig]) {
        roomWorkspace.scheduleRoomInitialization(
            at: tasksRootURL.appendingPathComponent(folderName, isDirectory: true), agents: agents
        )
    }

    func ensureRoomReady(for room: TaskRoom, agents: [AgentConfig]) async -> URL {
        let dir = roomDirectory(for: room)
        await roomWorkspace.ensureRoomReady(at: dir, agents: agents)
        return dir
    }

    func syncRoomInfrastructureAsync(at dir: URL, agents: [AgentConfig]) async {
        await roomWorkspace.syncRoomInfrastructure(at: dir, agents: agents)
    }

    func syncRoomInfrastructure(at dir: URL, agents: [AgentConfig]) {
        roomWorkspace.synchronous { $0.syncRoomInfrastructure(at: dir, agents: agents) }
    }

    public func readWorkspaceBriefAsync(in room: TaskRoom, limit: Int? = 1600) async -> String? {
        await roomWorkspace.readWorkspaceBrief(at: roomDirectory(for: room), limit: limit)
    }

    func saveWorkspaceBriefAsync(_ text: String, in room: TaskRoom, replacing previousText: String?) async -> FileCardItem? {
        await roomWorkspace.saveWorkspaceBrief(text, at: roomDirectory(for: room), replacing: previousText)
    }

    func writeWorkspaceTodoAsync(_ items: [TaskTodoItem], in room: TaskRoom) async {
        await roomWorkspace.writeWorkspaceTodo(items, at: roomDirectory(for: room))
    }

    func deleteWorkspaceTodoAsync(in room: TaskRoom) async {
        await roomWorkspace.deleteWorkspaceTodo(at: roomDirectory(for: room))
    }

    func readWorkspaceTodoAsync(in room: TaskRoom) async -> [TaskTodoItem]? {
        await roomWorkspace.readWorkspaceTodo(at: roomDirectory(for: room))
    }

    func copyAttachmentAsync(_ sourceURL: URL, into room: TaskRoom) async -> FileCardItem? {
        await roomWorkspace.copyAttachment(sourceURL, at: roomDirectory(for: room))
    }

    func copyAttachment(_ sourceURL: URL, into room: TaskRoom) -> FileCardItem? {
        let dir = roomDirectory(for: room)
        return roomWorkspace.synchronous { $0.copyAttachment(sourceURL, at: dir) }
    }

    func snapshotFileModificationDatesAsync(in room: TaskRoom) async -> [String: Date] {
        await roomWorkspace.snapshotFileModificationDates(at: roomDirectory(for: room))
    }

    func snapshotFileModificationDates(in room: TaskRoom) -> [String: Date] {
        let dir = roomDirectory(for: room)
        return roomWorkspace.synchronous { $0.snapshotFileModificationDates(at: dir) }
    }

    func detectChangedFilesAsync(in room: TaskRoom, comparedTo before: [String: Date]) async -> [FileCardItem] {
        await roomWorkspace.detectChangedFiles(at: roomDirectory(for: room), comparedTo: before)
    }

    func detectChangedFiles(in room: TaskRoom, comparedTo before: [String: Date]) -> [FileCardItem] {
        let dir = roomDirectory(for: room)
        return roomWorkspace.synchronous { $0.detectChangedFiles(at: dir, comparedTo: before) }
    }

    public func listVisibleFilesAsync(in room: TaskRoom) async -> [String] {
        await roomWorkspace.listVisibleFiles(at: roomDirectory(for: room))
    }

    // MARK: - Workspace history

    func beginRound(in room: TaskRoom) async throws -> WorkspaceHistory.Round {
        try await history.perform(at: roomDirectory(for: room)) { try $0.begin() }
    }

    struct FinishedRound: Sendable {
        let changes: [WorkspaceHistory.Change]
        let cards: [FileCardItem]
    }

    func finishRound(_ round: WorkspaceHistory.Round, in room: TaskRoom) async throws -> FinishedRound {
        try await history.perform(at: roomDirectory(for: room)) { history in
            let changes = try history.finish(round)
            let cards = changes.compactMap { change -> FileCardItem? in
                guard !change.isDeletion,
                      !change.path.split(separator: "/").contains(where: { $0.hasPrefix(".") }),
                      !["AGENTS.md", "CLAUDE.md", "GEMINI.md"].contains(change.path) else { return nil }
                let url = history.directory.appendingPathComponent(change.path)
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                return FileCardItem(fileName: url.lastPathComponent, relativePath: change.path, sizeBytes: size)
            }.sorted { $0.relativePath < $1.relativePath }
            return FinishedRound(changes: changes, cards: cards)
        }
    }

    @discardableResult
    func createSilentSnapshotAsync(in room: TaskRoom, label: String) async -> Bool {
        do {
            try await history.perform(at: roomDirectory(for: room)) { try $0.preserveRecoveryPoint(label: label) }
            return true
        } catch {
            return false
        }
    }

    func canUndoLastRoundAsync(in room: TaskRoom) async -> Bool {
        await history.perform(at: roomDirectory(for: room)) { $0.hasUndo() }
    }

    func previewLastRoundUndoAsync(in room: TaskRoom) async throws -> WorkspaceHistory.UndoPreview? {
        try await history.perform(at: roomDirectory(for: room)) { current in
            // A newer room may have been selected while this preview waited for a worker.
            try Task.checkCancellation()
            return try current.undoPreview()
        }
    }

    func applyCheckpointUndo(in room: TaskRoom, expectedAfter: String) async throws -> WorkspaceHistory.PendingUndo {
        try await history.perform(at: roomDirectory(for: room)) { try $0.startUndo(expectedAfter: expectedAfter) }
    }

    func finalizeCheckpointUndo(_ undo: WorkspaceHistory.PendingUndo, in room: TaskRoom) async throws {
        try await history.perform(at: roomDirectory(for: room)) { try $0.commitUndo(undo) }
    }

    func compensateCheckpointUndo(_ undo: WorkspaceHistory.PendingUndo, in room: TaskRoom) async throws {
        try await history.perform(at: roomDirectory(for: room)) { try $0.compensateUndo(undo) }
    }

    func saveUndoState(_ state: PersistedAppState) async throws {
        try await persistence.saveUndoState(state)
    }

    func recoverUndoTransactions(in rooms: [TaskRoom]) async -> [String] {
        await history.recoverUndoTransactions(rooms, under: tasksRootURL)
    }
}
