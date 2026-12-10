import Foundation
import Darwin

/// Manages ~/GlassCrew/ directory layout:
/// - ~/GlassCrew/MEMORY.md (Global shared memory across all rooms & models)
/// - ~/GlassCrew/Skills/   (Unified shared Agent Skills library, auto-symlinked into every room)
/// - ~/GlassCrew/Tasks/<folderName>/ (1 room = 1 isolated shared folder + silent local git snapshots)
///
/// All disk writes and git subprocesses are engineered to run asynchronously off @MainActor
/// so room creation, switching, and UI rendering remain instantaneous (<5ms).
final class WorkspaceManager: @unchecked Sendable {
    static let shared = WorkspaceManager()

    let rootURL: URL
    let tasksRootURL: URL
    let sharedSkillsURL: URL
    let globalMemoryURL: URL
    let stateFileURL: URL
    let usageLedgerURL: URL

    private let ioQueue = DispatchQueue(label: "app.glasscrew.workspace.io", qos: .utility)
    private let gitQueue = DispatchQueue(label: "app.glasscrew.workspace.git", qos: .utility)
    private let initLock = NSLock()
    private var pendingRoomInits: [String: Task<Void, Never>] = [:]
    private var fileInventories: [String: WorkspaceFileInventory] = [:] // ioQueue
    private var repository: CrewRepository?
    private var profileLock: ProfileLock?
    private var usageAvailable = false
    private var pendingState: PersistedAppState?
    private var pendingUsage: [UsageWrite] = []
    private var stateSaveError: String?
    private var usageSaveError: String?
    static let storageFailure = Notification.Name("CrackCrew.workspace.storageFailure")

    struct StorageNotice: Sendable {
        let stateError: String?
        let usageError: String?
    }

    private enum UsageWrite {
        case replace([UsageLedgerEntry])
        case append(UsageLedgerEntry)
    }

    private final class ProfileLock {
        let fd: Int32

        init(root: URL) throws {
            let path = root.appendingPathComponent(".crew-storage.lock").path
            let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw LocalSQLite.Failure(message: "无法锁定本地任务目录。") }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                Darwin.close(fd)
                throw LocalSQLite.Failure(message: "已有 CrackCrew 实例在写入此任务目录。关闭其他实例后重新打开即可恢复写入。")
            }
            self.fd = fd
        }

        deinit { Darwin.close(fd) }
    }

    init(rootOverride: URL? = nil) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let legacyRoot = home.appendingPathComponent("GlassCrew", isDirectory: true)
        let overridden = rootOverride ?? ProcessInfo.processInfo.environment["CRACKCREW_DATA_ROOT"]
            .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
        let targetRoot = overridden ?? home.appendingPathComponent("CrackCrew", isDirectory: true)

        if overridden == nil && fm.fileExists(atPath: legacyRoot.path) && !fm.fileExists(atPath: targetRoot.path) {
            try? fm.moveItem(at: legacyRoot, to: targetRoot)
        }

        self.rootURL = targetRoot.resolvingSymlinksInPath()
        self.tasksRootURL = rootURL.appendingPathComponent("Tasks", isDirectory: true)
        self.sharedSkillsURL = rootURL.appendingPathComponent("Skills", isDirectory: true)
        self.globalMemoryURL = rootURL.appendingPathComponent("MEMORY.md")
        self.stateFileURL = rootURL.appendingPathComponent("state.json")
        self.usageLedgerURL = rootURL.appendingPathComponent("usage.json")

        // Existing room links are checked when their workspace is opened.
        try? fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    private func seedStarterFilesIfNeeded() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: globalMemoryURL.path) {
            let initialMemory = """
            # 全局长期记忆（所有 AI 同事共享）

            - 沟通偏好：结论优先、简短自然、像共事同事一样说话；不堆砌无用客套。
            - 协作习惯：最终交付尽量可直接复制或直接打开查看；区分已验证事实与待确认事项。
            """
            try? initialMemory.write(to: globalMemoryURL, atomically: true, encoding: .utf8)
        }

        let skillsReadme = sharedSkillsURL.appendingPathComponent("README.md")
        if !fm.fileExists(atPath: skillsReadme.path) {
            let content = """
            # CrackCrew 共享 Skill 库

            把任何标准 `SKILL.md` 技能文件夹（例如 `my-skill/SKILL.md`）放进这个目录，
            CrackCrew 会自动通过软链接同步给所有新任务的 `agy`（Neon）、`codex`（GPT）、`opencode`（DeepSeek）和 `claude`。

            注意：只放通用方法论/脚本类 Skill；强绑定单一厂商专属工具的 Skill 留在原厂目录即可。
            """
            try? content.write(to: skillsReadme, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - State Persistence

    struct StartupData {
        var state: PersistedAppState?
        var usage: [UsageLedgerEntry] = []
        var errors: [String] = []
        var readOnlyReason: String?
    }

    func loadStartupData() async -> StartupData {
        await withCheckedContinuation { continuation in
            ioQueue.async { [self] in
                var data = StartupData()
                do {
                    if profileLock == nil {
                        do {
                            profileLock = try ProfileLock(root: rootURL)
                        } catch {
                            data.readOnlyReason = error.localizedDescription
                        }
                    }
                    let repository = try CrewRepository(root: rootURL, readOnly: profileLock == nil)
                    self.repository = repository
                    do {
                        data.state = try repository.loadState()
                        if let issue = repository.stateRecoveryMessage { data.readOnlyReason = issue }
                    } catch {
                        data.readOnlyReason = "聊天记录：\(error.localizedDescription)"
                    }
                    do {
                        data.usage = try repository.loadUsage()
                        usageAvailable = data.readOnlyReason == nil
                    } catch { data.errors.append("用量：\(error.localizedDescription)") }
                    if data.readOnlyReason == nil {
                        let fm = FileManager.default
                        try fm.createDirectory(at: tasksRootURL, withIntermediateDirectories: true)
                        try fm.createDirectory(at: sharedSkillsURL, withIntermediateDirectories: true)
                        seedStarterFilesIfNeeded()
                    }
                } catch {
                    data.readOnlyReason = data.readOnlyReason ?? error.localizedDescription
                }
                continuation.resume(returning: data)
            }
        }
    }

    func saveStateAsync(_ state: PersistedAppState) {
        ioQueue.async { [self] in
            pendingState = state
            commitPendingWrites()
        }
    }

    func saveUsageLedgerAsync(_ entries: [UsageLedgerEntry]) {
        ioQueue.async { [self] in
            guard usageAvailable else { return }
            pendingUsage = [.replace(entries)]
            commitPendingWrites()
        }
    }

    func appendUsageAsync(_ entry: UsageLedgerEntry) {
        ioQueue.async { [self] in
            guard usageAvailable else { return }
            pendingUsage.append(.append(entry))
            commitPendingWrites()
        }
    }

    private func commitPendingWrites() {
        guard let repository, profileLock != nil else { return }
        let oldStateError = stateSaveError
        let oldUsageError = usageSaveError
        if let state = pendingState {
            do {
                try repository.saveState(state)
                pendingState = nil
                stateSaveError = nil
            } catch {
                stateSaveError = "聊天记录未保存：\(error.localizedDescription)"
            }
        }
        var committed = 0
        for write in pendingUsage {
            do {
                switch write {
                case .append(let entry): try repository.appendUsage(entry)
                case .replace(let ledger): try repository.saveUsage(ledger)
                }
                committed += 1
                usageSaveError = nil
            } catch {
                usageSaveError = "用量记录未保存：\(error.localizedDescription)"
                break
            }
        }
        if committed > 0 { pendingUsage.removeFirst(committed) }
        if oldStateError != stateSaveError || oldUsageError != usageSaveError {
            let notice = StorageNotice(stateError: stateSaveError, usageError: usageSaveError)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.storageFailure, object: notice)
            }
        }
    }

    @discardableResult
    func flushPersistence() async -> [String] {
        await withCheckedContinuation { continuation in
            ioQueue.async { [self] in
                commitPendingWrites()
                continuation.resume(returning: [stateSaveError, usageSaveError].compactMap { $0 })
            }
        }
    }

    func flushChatBeforeRunning() async -> Bool {
        await withCheckedContinuation { continuation in
            ioQueue.async { [self] in
                commitPendingWrites()
                continuation.resume(returning: profileLock != nil && stateSaveError == nil)
            }
        }
    }

    // MARK: - Global Memory & Shared Skills

    func readGlobalMemory() -> String {
        (try? String(contentsOf: globalMemoryURL, encoding: .utf8)) ?? ""
    }

    func readGlobalMemoryAsync() async -> String {
        await withCheckedContinuation { cont in
            ioQueue.async { [self] in
                cont.resume(returning: readGlobalMemory())
            }
        }
    }

    func saveGlobalMemory(_ text: String) {
        ioQueue.async { [globalMemoryURL] in
            try? text.write(to: globalMemoryURL, atomically: true, encoding: .utf8)
        }
    }

    func saveGlobalMemoryAsync(_ text: String) async {
        await withCheckedContinuation { cont in
            ioQueue.async { [globalMemoryURL] in
                try? text.write(to: globalMemoryURL, atomically: true, encoding: .utf8)
                cont.resume()
            }
        }
    }

    func listSharedSkillNames() -> [String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: sharedSkillsURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        return items.compactMap { url in
            let skillFile = url.appendingPathComponent("SKILL.md")
            return fm.fileExists(atPath: skillFile.path) ? url.lastPathComponent : nil
        }.sorted()
    }

    func listSharedSkillNamesAsync() async -> [String] {
        await withCheckedContinuation { cont in
            ioQueue.async { [self] in
                cont.resume(returning: listSharedSkillNames())
            }
        }
    }

    // MARK: - Room Directory Setup (Instant name generation + background init)

    func roomDirectory(for room: TaskRoom) -> URL {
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

    /// Schedules folder creation, symlinks, AGENTS.md, and silent git initialization off MainActor.
    func initializeRoomFolderInBackground(folderName: String, agents: [AgentConfig]) {
        let dir = tasksRootURL.appendingPathComponent(folderName, isDirectory: true)
        let task = Task.detached(priority: .utility) { [self] in
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.createDirectory(at: dir.appendingPathComponent("notes", isDirectory: true), withIntermediateDirectories: true)
            try? fm.createDirectory(at: dir.appendingPathComponent("attachments", isDirectory: true), withIntermediateDirectories: true)
            syncRoomInfrastructure(at: dir, agents: agents)
            _ = try? await gitOperation(at: dir) { try $0.initializeIfNeeded() }
        }

        storePendingInit(task, for: folderName)

        Task.detached(priority: .utility) { [self] in
            await task.value
            removePendingInit(for: folderName)
        }
    }

    private func storePendingInit(_ task: Task<Void, Never>, for folderName: String) {
        initLock.withLock {
            pendingRoomInits[folderName] = task
        }
    }

    private func removePendingInit(for folderName: String) {
        _ = initLock.withLock {
            pendingRoomInits.removeValue(forKey: folderName)
        }
    }

    private func pendingInitTask(for folderName: String) -> Task<Void, Never>? {
        initLock.withLock {
            pendingRoomInits[folderName]
        }
    }

    /// Awaits pending background initialization for a room if it is still running.
    func ensureRoomReady(for room: TaskRoom, agents: [AgentConfig]) async -> URL {
        if let pending = pendingInitTask(for: room.folderName) {
            await pending.value
        }

        let dir = roomDirectory(for: room)
        if !FileManager.default.fileExists(atPath: dir.path) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                ioQueue.async { [self] in
                    let fm = FileManager.default
                    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    try? fm.createDirectory(at: dir.appendingPathComponent("notes", isDirectory: true), withIntermediateDirectories: true)
                    try? fm.createDirectory(at: dir.appendingPathComponent("attachments", isDirectory: true), withIntermediateDirectories: true)
                    syncRoomInfrastructure(at: dir, agents: agents)
                    cont.resume()
                }
            }
        }
        return dir
    }

    func syncRoomInfrastructureAsync(at dir: URL, agents: [AgentConfig]) async {
        await withCheckedContinuation { cont in
            ioQueue.async { [self] in
                syncRoomInfrastructure(at: dir, agents: agents)
                cont.resume()
            }
        }
    }

    func syncRoomInfrastructure(at dir: URL, agents: [AgentConfig]) {
        let fm = FileManager.default
        // 1. Auto-link shared Skill library for agy, codex, opencode (.agents/skills & .opencode/skills) & claude (.claude/skills)
        let dotAgents = dir.appendingPathComponent(".agents", isDirectory: true)
        let dotClaude = dir.appendingPathComponent(".claude", isDirectory: true)
        let dotOpenCode = dir.appendingPathComponent(".opencode", isDirectory: true)
        try? fm.createDirectory(at: dotAgents, withIntermediateDirectories: true)
        try? fm.createDirectory(at: dotClaude, withIntermediateDirectories: true)
        try? fm.createDirectory(at: dotOpenCode, withIntermediateDirectories: true)

        ensureSymlink(at: dotAgents.appendingPathComponent("skills"), destination: sharedSkillsURL)
        ensureSymlink(at: dotClaude.appendingPathComponent("skills"), destination: sharedSkillsURL)
        ensureSymlink(at: dotOpenCode.appendingPathComponent("skills"), destination: sharedSkillsURL)

        // 2. Write lean unified AGENTS.md (read natively by codex, opencode, agy) & link GEMINI.md / CLAUDE.md
        let rosterLines = agents.filter(\.isEnabled).map { agent in
            "- `@\(agent.handle)`（\(agent.name)）：\(agent.roleSummary)"
        }.joined(separator: "\n")

        let memoryText = readGlobalMemory().trimmingCharacters(in: .whitespacesAndNewlines)
        let skillNames = listSharedSkillNames()
        let skillsSection: String = {
            guard !skillNames.isEmpty else { return "" }
            let lines = skillNames.map { "- `.agents/skills/\($0)/SKILL.md`" }.joined(separator: "\n")
            return """

            ## 共享技能库（涉及对应任务时请先读取对应 SKILL.md 并按规范执行）
            \(lines)
            （如需读写 PDF/Word/Excel/PPT，可直接调用 `~/CrackCrew/.venv/bin/python`）
            """
        }()

        let agentsDoc = """
        # CrackCrew 协作规范

        当前工作目录是本任务的共享工作区，所有成员共用此处文件。

        ## 成员分工
        \(rosterLines)

        ## 协作约定
        1. **单回合闭环（禁空口预告）**：轮到你时，在同一回合内直接完成「读文件 → 落盘修改 → 核对」，**严禁只回复“收到/我先看看/马上改”就结束回合**。
        2. **长文落盘、气泡只讲结论**：代码、完整方案与文档直接写入当前目录；独立评审或草稿写入 `notes/<你的名字>-*.md`（避免覆盖他人独立稿件）。群聊全程简体中文、**禁止输出英文工作独白**，只用 3–5 句简洁汇报结论、关键改动与产出文件名。
        3. **按需交棒、收尾即止**：普通提及同事不会触发接力；仅当明确需要下一位同事按分工接手时，在最后一行写：
           `[[NEXT: @handle | 具体任务与要读的文件]]`
           每次最多派给一位同事；**如果你是最后一步、任务已达成或需要用户拍板，直接向用户汇报收尾，严禁再写 `[[NEXT]]` 回传总控报备**。
        4. **多步任务进度板（仅拆解 ≥2 步复杂任务时使用，普通闲聊/单步问答不要输出）**：
           当你在规划或推进多步协作任务时，可在回复末尾附一块极简任务清单（系统会自动同步到右上角悬浮进度板与 `notes/TODO.md`，并从正文中剥离）：
           ```
           [[TODO]]
           [done] 已完成步骤简述 | @handle
           [doing] 当前进行中步骤 | @handle
           [todo] 下一步待办与预分配 | @handle
           [[/TODO]]
           ```
        \(skillsSection)

        ## 全局长期记忆
        \(memoryText)
        """

        let agentsMD = dir.appendingPathComponent("AGENTS.md")
        // Prompt-Cache Preservation: NEVER rewrite AGENTS.md if content is byte-identical!
        // Preserving file mtime & exact bytes keeps every CLI's System Prompt prefix cache hot.
        let existingDoc = try? String(contentsOf: agentsMD, encoding: .utf8)
        if existingDoc != agentsDoc,
           existingDoc == nil || existingDoc?.hasPrefix("# CrackCrew 协作规范") == true
               || existingDoc?.hasPrefix("# GlassCrew 协作规范") == true {
            try? agentsDoc.write(to: agentsMD, atomically: true, encoding: .utf8)
        }
        ensureSymlink(at: dir.appendingPathComponent("GEMINI.md"), destination: agentsMD)
        ensureSymlink(at: dir.appendingPathComponent("CLAUDE.md"), destination: agentsMD)
    }

    /// Reads optional structured brief (`notes/BRIEF.md`) for lean cross-model context handoff.
    func readWorkspaceBriefAsync(in room: TaskRoom, limit: Int? = 1600) async -> String? {
        let briefURL = roomDirectory(for: room).appendingPathComponent("notes/BRIEF.md")
        return await withCheckedContinuation { cont in
            ioQueue.async {
                guard let text = try? String(contentsOf: briefURL, encoding: .utf8) else {
                    cont.resume(returning: nil)
                    return
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                cont.resume(returning: trimmed.isEmpty ? nil : limit.map { String(trimmed.prefix($0)) } ?? trimmed)
            }
        }
    }

    /// Saves compressed consensus summary to `notes/BRIEF.md` and returns its FileCardItem.
    func saveWorkspaceBriefAsync(_ text: String, in room: TaskRoom, replacing previousText: String?) async -> FileCardItem? {
        let notesDir = roomDirectory(for: room).appendingPathComponent("notes", isDirectory: true)
        let briefURL = notesDir.appendingPathComponent("BRIEF.md")
        return await withCheckedContinuation { cont in
            ioQueue.async {
                let fm = FileManager.default
                do {
                    try fm.createDirectory(at: notesDir, withIntermediateDirectories: true)
                    let current = fm.fileExists(atPath: briefURL.path)
                        ? try String(contentsOf: briefURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    guard current == (previousText ?? "") else {
                        cont.resume(returning: nil)
                        return
                    }
                    try text.write(to: briefURL, atomically: true, encoding: .utf8)
                    let size = (try? fm.attributesOfItem(atPath: briefURL.path)[.size] as? Int64) ?? Int64(text.utf8.count)
                    cont.resume(returning: FileCardItem(fileName: "BRIEF.md", relativePath: "notes/BRIEF.md", sizeBytes: size))
                } catch {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    /// Persists the room's structured Todo checklist to `notes/TODO.md` (byte-identical write guard for prompt cache!).
    func writeWorkspaceTodoAsync(_ items: [TaskTodoItem], in room: TaskRoom) async {
        let notesDir = roomDirectory(for: room).appendingPathComponent("notes", isDirectory: true)
        let todoURL = notesDir.appendingPathComponent("TODO.md")
        let markdown = Self.formatTodoMarkdown(items)
        await withCheckedContinuation { cont in
            ioQueue.async {
                let fm = FileManager.default
                try? fm.createDirectory(at: notesDir, withIntermediateDirectories: true)
                let existing = try? String(contentsOf: todoURL, encoding: .utf8)
                if existing != markdown {
                    try? markdown.write(to: todoURL, atomically: true, encoding: .utf8)
                }
                cont.resume()
            }
        }
    }

    /// Removes `notes/TODO.md` when the user explicitly clears the room's floating Todo board.
    func deleteWorkspaceTodoAsync(in room: TaskRoom) async {
        let todoURL = roomDirectory(for: room).appendingPathComponent("notes/TODO.md")
        await withCheckedContinuation { cont in
            ioQueue.async {
                try? FileManager.default.removeItem(at: todoURL)
                cont.resume()
            }
        }
    }

    /// Reads `notes/TODO.md` if an AI colleague directly edited the Markdown checklist on disk.
    func readWorkspaceTodoAsync(in room: TaskRoom) async -> [TaskTodoItem]? {
        let todoURL = roomDirectory(for: room).appendingPathComponent("notes/TODO.md")
        return await withCheckedContinuation { cont in
            ioQueue.async {
                guard let content = try? String(contentsOf: todoURL, encoding: .utf8) else {
                    cont.resume(returning: nil)
                    return
                }
                let parsed = Self.parseTodoLines(from: content)
                cont.resume(returning: parsed.isEmpty ? nil : parsed)
            }
        }
    }

    static func formatTodoMarkdown(_ items: [TaskTodoItem]) -> String {
        var lines: [String] = ["# 任务进度清单 (CrackCrew)", ""]
        for item in items {
            let box: String
            switch item.status {
            case .done: box = "[x]"
            case .inProgress: box = "[-]"
            case .pending: box = "[ ]"
            }
            if let handle = item.assigneeHandle, !handle.isEmpty {
                lines.append("- \(box) \(item.title) | @\(handle)")
            } else {
                lines.append("- \(box) \(item.title)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Tolerant parser for both `[[TODO]]` blocks and standard Markdown `- [x] / [-] / [ ]` checklists.
    static func parseTodoLines(from block: String) -> [TaskTodoItem] {
        var items: [TaskTodoItem] = []
        let pattern = #"^(?:[-*•]\s*|\d+\.\s*)?\[([^\]]*)\]\s*(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }

        for rawLine in block.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let nsLine = line as NSString
            guard let m = regex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)) else { continue }

            let token = nsLine.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let rest = nsLine.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rest.isEmpty else { continue }

            let status: TodoItemStatus
            if token == "x" || token == "done" || token == "✓" || token == "✔" || token == "完成" || token == "已完成" {
                status = .done
            } else if token == "-" || token == "doing" || token == "in_progress" || token == "in-progress" || token == "active" || token == "进行中" {
                status = .inProgress
            } else {
                status = .pending
            }

            var titlePart = rest
            var assignee: String? = nil

            // Split optional trailing `| @handle` (supports half-width | and full-width ｜)
            let splitParts = rest.components(separatedBy: CharacterSet(charactersIn: "|｜"))
            if splitParts.count >= 2 {
                let lastSeg = splitParts.last!.trimmingCharacters(in: .whitespacesAndNewlines)
                if let atIdx = lastSeg.firstIndex(of: "@") {
                    let afterAt = String(lastSeg[lastSeg.index(after: atIdx)...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .components(separatedBy: .whitespaces)
                        .first ?? ""
                    let cleanHandle = afterAt.trimmingCharacters(in: CharacterSet(charactersIn: "()（）,，.。"))
                    if !cleanHandle.isEmpty {
                        assignee = cleanHandle.lowercased()
                        titlePart = splitParts.dropLast().joined(separator: " | ").trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }

            guard !titlePart.isEmpty else { continue }
            items.append(TaskTodoItem(title: titlePart, status: status, assigneeHandle: assignee))
        }
        return items
    }

    /// Fallback extractor for natural-language numbered multi-step plans from an Orchestrator
    /// (e.g. "1. **@dsfree 起草**：...", "2. **@mimo 审阅补漏**：...", "3. **我（@hy4）终稿**：...")
    /// so lightweight/free models still reliably populate the floating Todo board without memorizing syntax!
    static func extractNaturalNumberedPlan(from text: String, knownHandles: Set<String>) -> [TaskTodoItem] {
        guard !knownHandles.isEmpty else { return [] }
        let linePattern = #"^\s*(?:\*{0,2})?(?:第?[1-9][0-9]?[步、\.．\):：]|\([1-9]\))\s*(.+)$"#
        let handlePattern = #"@([A-Za-z0-9_\-\u4e00-\u9fa5]+)"#
        guard let lineRegex = try? NSRegularExpression(pattern: linePattern),
              let handleRegex = try? NSRegularExpression(pattern: handlePattern) else { return [] }

        var candidates: [TaskTodoItem] = []
        var assignedCount = 0

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let nsLine = line as NSString
            guard let m = lineRegex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)) else { continue }
            var body = nsLine.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }

            // Extract first known @handle mentioned on this numbered step
            let nsBody = body as NSString
            let hMatches = handleRegex.matches(in: body, range: NSRange(location: 0, length: nsBody.length))
            var matchedHandle: String? = nil
            for hm in hMatches {
                let tok = nsBody.substring(with: hm.range(at: 1)).lowercased()
                if knownHandles.contains(tok) {
                    matchedHandle = tok
                    break
                }
            }
            if matchedHandle != nil { assignedCount += 1 }

            // Strip markdown bold markers & tidy into a crisp 1-line step title
            body = body.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Shorten overly long explanations after "：" or ":" to keep the floating card crisp
            if body.count > 34 {
                if let sepRange = body.range(of: "：") ?? body.range(of: ":") {
                    let head = String(body[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let tail = String(body[sepRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                    let compactTail = String(tail.prefix(24))
                    body = head.count >= 4 ? "\(head)：\(compactTail)\(tail.count > 24 ? "…" : "")" : String(body.prefix(34)) + "…"
                } else {
                    body = String(body.prefix(34)) + "…"
                }
            }

            candidates.append(TaskTodoItem(
                title: body,
                status: candidates.isEmpty ? .inProgress : .pending,
                assigneeHandle: matchedHandle
            ))
        }

        // Require >= 2 numbered steps AND at least 2 explicit teammate @handle assignments
        // so normal numbered answers/lists never falsely trigger the Todo board!
        guard candidates.count >= 2 && assignedCount >= 2 else { return [] }
        return Array(candidates.prefix(8))
    }

    func copyAttachmentAsync(_ sourceURL: URL, into room: TaskRoom) async -> FileCardItem? {
        await withCheckedContinuation { cont in
            ioQueue.async { [self] in
                cont.resume(returning: copyAttachment(sourceURL, into: room))
            }
        }
    }

    func copyAttachment(_ sourceURL: URL, into room: TaskRoom) -> FileCardItem? {
        let fm = FileManager.default
        let dir = roomDirectory(for: room)
        let attachmentsDir = dir.appendingPathComponent("attachments", isDirectory: true)
        try? fm.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)

        var targetName = sourceURL.lastPathComponent
        var destURL = attachmentsDir.appendingPathComponent(targetName)
        var suffix = 2
        while fm.fileExists(atPath: destURL.path) {
            let base = sourceURL.deletingPathExtension().lastPathComponent
            let ext = sourceURL.pathExtension
            targetName = ext.isEmpty ? "\(base)-\(suffix)" : "\(base)-\(suffix).\(ext)"
            destURL = attachmentsDir.appendingPathComponent(targetName)
            suffix += 1
        }

        do {
            try fm.copyItem(at: sourceURL, to: destURL)
            let size = (try? fm.attributesOfItem(atPath: destURL.path)[.size] as? Int64) ?? 0
            return FileCardItem(fileName: targetName, relativePath: "attachments/\(targetName)", sizeBytes: size)
        } catch {
            return nil
        }
    }

    // MARK: - File Inventory & Diff Detection (For Clickable Cards in Chat)

    func snapshotFileModificationDatesAsync(in room: TaskRoom) async -> [String: Date] {
        await withCheckedContinuation { cont in
            ioQueue.async { [self] in
                cont.resume(returning: snapshotFileModificationDates(in: room))
            }
        }
    }

    func snapshotFileModificationDates(in room: TaskRoom) -> [String: Date] {
        let fm = FileManager.default
        let dir = roomDirectory(for: room)
        var map: [String: Date] = [:]
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return map }

        let ignoredNames: Set<String> = ["AGENTS.md", "GEMINI.md", "CLAUDE.md"]
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            guard let rel = Self.relativePath(of: fileURL, inside: dir) else { continue }
            if ignoredNames.contains(rel) || rel.hasPrefix(".") { continue }
            map[rel] = vals.contentModificationDate ?? .distantPast
        }
        return map
    }

    func detectChangedFilesAsync(in room: TaskRoom, comparedTo before: [String: Date]) async -> [FileCardItem] {
        await withCheckedContinuation { cont in
            ioQueue.async { [self] in
                cont.resume(returning: detectChangedFiles(in: room, comparedTo: before))
            }
        }
    }

    func detectChangedFiles(in room: TaskRoom, comparedTo before: [String: Date]) -> [FileCardItem] {
        let fm = FileManager.default
        let dir = roomDirectory(for: room)
        let after = snapshotFileModificationDates(in: room)
        var changed: [FileCardItem] = []

        for (rel, modDate) in after {
            if modDate != before[rel] {
                let fullURL = dir.appendingPathComponent(rel)
                let size = (try? fm.attributesOfItem(atPath: fullURL.path)[.size] as? Int64) ?? 0
                changed.append(FileCardItem(fileName: fullURL.lastPathComponent, relativePath: rel, sizeBytes: size))
            }
        }
        return changed.sorted { $0.relativePath < $1.relativePath }
    }

    func listVisibleFilesAsync(in room: TaskRoom) async -> [String] {
        await withCheckedContinuation { cont in
            ioQueue.async { [self] in
                let root = roomDirectory(for: room).resolvingSymlinksInPath()
                let key = root.path
                if let cached = fileInventories[key], cached.isCurrent() {
                    cont.resume(returning: cached.paths)
                    return
                }
                var fresh = WorkspaceFileInventory(root: root)
                if !fresh.isCurrent() { fresh = WorkspaceFileInventory(root: root) }
                fileInventories.removeValue(forKey: key)
                let entryBudget = 32_768
                if fresh.entryCount <= entryBudget {
                    if fileInventories.count >= 16 ||
                        fileInventories.values.reduce(fresh.entryCount, { $0 + $1.entryCount }) > entryBudget {
                        fileInventories.removeAll()
                    }
                    fileInventories[key] = fresh
                }
                cont.resume(returning: fresh.paths)
            }
        }
    }

    // MARK: - Workspace history

    private func gitOperation<T: Sendable>(at directory: URL, _ operation: @escaping @Sendable (WorkspaceHistory) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            gitQueue.async {
                continuation.resume(with: Result { try operation(WorkspaceHistory(directory: directory)) })
            }
        }
    }

    func beginRound(in room: TaskRoom) async throws -> WorkspaceHistory.Round {
        try await gitOperation(at: roomDirectory(for: room)) { try $0.begin() }
    }

    struct FinishedRound: Sendable {
        let changes: [WorkspaceHistory.Change]
        let cards: [FileCardItem]
    }

    func finishRound(_ round: WorkspaceHistory.Round, in room: TaskRoom) async throws -> FinishedRound {
        try await gitOperation(at: roomDirectory(for: room)) { history in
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
            try await gitOperation(at: roomDirectory(for: room)) { try $0.preserveRecoveryPoint(label: label) }
            return true
        } catch {
            return false
        }
    }

    func canUndoLastRoundAsync(in room: TaskRoom) async -> Bool {
        (try? await gitOperation(at: roomDirectory(for: room)) { $0.hasUndo() }) ?? false
    }

    func previewLastRoundUndoAsync(in room: TaskRoom) async throws -> WorkspaceHistory.UndoPreview? {
        try await gitOperation(at: roomDirectory(for: room)) { try $0.undoPreview() }
    }

    func applyCheckpointUndo(in room: TaskRoom, expectedAfter: String) async throws -> WorkspaceHistory.PendingUndo {
        try await gitOperation(at: roomDirectory(for: room)) { try $0.startUndo(expectedAfter: expectedAfter) }
    }

    func finalizeCheckpointUndo(_ undo: WorkspaceHistory.PendingUndo, in room: TaskRoom) async throws {
        try await gitOperation(at: roomDirectory(for: room)) { try $0.commitUndo(undo) }
    }

    func compensateCheckpointUndo(_ undo: WorkspaceHistory.PendingUndo, in room: TaskRoom) async throws {
        try await gitOperation(at: roomDirectory(for: room)) { try $0.compensateUndo(undo) }
    }

    func saveUndoState(_ state: PersistedAppState) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ioQueue.async { [self] in
                continuation.resume(with: Result {
                    guard let repository, profileLock != nil else { throw LocalSQLite.Failure(message: "存储不可用") }
                    try repository.saveState(state)
                    pendingState = nil
                })
            }
        }
    }

    func recoverUndoTransactions(in rooms: [TaskRoom]) async -> [String] {
        await withCheckedContinuation { continuation in
            gitQueue.async { [self] in
                let errors = rooms.compactMap { room -> String? in
                    let history = WorkspaceHistory(directory: roomDirectory(for: room))
                    guard history.mayNeedUndoRecovery else { return nil }
                    do {
                        try history.recoverUndo(persistedAfter: room.lastAppliedUndo)
                        return nil
                    } catch {
                        return "\(room.title) 的检查点回退等待恢复。\(error.localizedDescription)"
                    }
                }
                continuation.resume(returning: errors)
            }
        }
    }

    private func ensureSymlink(at linkURL: URL, destination: URL) {
        let fm = FileManager.default
        if let target = try? fm.destinationOfSymbolicLink(atPath: linkURL.path) {
            let existing = URL(fileURLWithPath: target, relativeTo: linkURL.deletingLastPathComponent()).standardizedFileURL.path
            guard existing != destination.standardizedFileURL.path else { return }
            let legacyRoot = fm.homeDirectoryForCurrentUser.appendingPathComponent("GlassCrew").path + "/"
            let newRoot = rootURL.path + "/"
            guard existing.hasPrefix(legacyRoot),
                  existing.dropFirst(legacyRoot.count) == destination.path.dropFirst(newRoot.count) else { return }
            do { try fm.removeItem(at: linkURL) } catch { return }
        } else if (try? fm.attributesOfItem(atPath: linkURL.path)) != nil {
            return
        }
        try? fm.createSymbolicLink(at: linkURL, withDestinationURL: destination)
    }
}
