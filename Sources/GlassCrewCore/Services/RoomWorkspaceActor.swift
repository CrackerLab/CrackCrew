import Dispatch
import Foundation

/// Serializes room files and caches independently of SQLite and Git subprocesses.
actor RoomWorkspaceActor {
    private let executor = WorkspaceSerialExecutor(label: "app.glasscrew.workspace.files")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    private let rootURL: URL
    private let tasksRootURL: URL
    private let sharedSkillsURL: URL
    private let globalMemoryURL: URL
    private let history: WorkspaceHistoryActor
    private var pendingRoomInits: [URL: Task<Void, Never>] = [:]
    private var fileInventories: [String: WorkspaceFileInventory] = [:]

    init(rootURL: URL, tasksRootURL: URL, sharedSkillsURL: URL, globalMemoryURL: URL, history: WorkspaceHistoryActor) {
        self.rootURL = rootURL
        self.tasksRootURL = tasksRootURL
        self.sharedSkillsURL = sharedSkillsURL
        self.globalMemoryURL = globalMemoryURL
        self.history = history
    }

    func prepareProfile() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: tasksRootURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: sharedSkillsURL, withIntermediateDirectories: true)
        seedStarterFilesIfNeeded()
    }

    private func seedStarterFilesIfNeeded() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: globalMemoryURL.path) {
            let initialMemory = """
            # 全局长期记忆（所有 AI 同事共享）

            - 沟通偏好：结论优先、简短自然、像共事同事一样说话；不堆砌无用客套。
            - 协作习惯：最终交付尽量可直接复制或直接打开查看；区分已验证事实与待确认事项。
            """
            try? GlobalMemoryFile.create(Data(initialMemory.utf8), at: globalMemoryURL)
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

    static func readGlobalMemory(at url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    func readGlobalMemory() -> String {
        Self.readGlobalMemory(at: globalMemoryURL)
    }

    func readGlobalMemoryForEditing() throws -> GlobalMemorySnapshot {
        try GlobalMemoryFile.read(at: globalMemoryURL)
    }

    func saveGlobalMemory(_ text: String, replacing original: GlobalMemorySnapshot) throws -> GlobalMemorySnapshot {
        try GlobalMemoryFile.write(text, replacing: original, at: globalMemoryURL)
    }

    static func listSharedSkillNames(at sharedSkillsURL: URL) -> [String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: sharedSkillsURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        return items.compactMap { url in
            let skillFile = url.appendingPathComponent("SKILL.md")
            return fm.fileExists(atPath: skillFile.path) ? url.lastPathComponent : nil
        }.sorted()
    }

    func listSharedSkillNames() -> [String] {
        Self.listSharedSkillNames(at: sharedSkillsURL)
    }

    nonisolated func scheduleRoomInitialization(at dir: URL, agents: [AgentConfig]) {
        executor.async {
            self.assumeIsolated { $0.initializeRoomInBackground(at: dir, agents: agents) }
        }
    }

    private func initializeRoomInBackground(at dir: URL, agents: [AgentConfig]) {
        executor.checkIsolated()
        prepareRoom(at: dir, agents: agents)
        guard pendingRoomInits[dir] == nil else { return }

        pendingRoomInits[dir] = Task(priority: .utility) {
            _ = try? await history.perform(at: dir) { try $0.initializeIfNeeded() }
            executor.checkIsolated()
            pendingRoomInits.removeValue(forKey: dir)
        }
    }

    func ensureRoomReady(at dir: URL, agents: [AgentConfig]) async {
        executor.checkIsolated()
        if let pending = pendingRoomInits[dir] {
            await pending.value
        }
        if !FileManager.default.fileExists(atPath: dir.path) {
            prepareRoom(at: dir, agents: agents)
        }
    }

    private func prepareRoom(at dir: URL, agents: [AgentConfig]) {
        let fm = FileManager.default
        for folder in ["notes", "attachments"] {
            let url = dir.appendingPathComponent(folder, isDirectory: true)
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        syncRoomInfrastructure(at: dir, agents: agents)
    }

    // The legacy synchronous entry points share the actor's executor with async callers.
    nonisolated func synchronous<T: Sendable>(_ operation: @Sendable (isolated RoomWorkspaceActor) -> T) -> T {
        executor.sync { assumeIsolated(operation) }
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

        let memoryText = Self.readGlobalMemory(at: globalMemoryURL).trimmingCharacters(in: .whitespacesAndNewlines)
        let skillNames = Self.listSharedSkillNames(at: sharedSkillsURL)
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
           仅执行时使用独立标记行，不要放入代码围栏。语法示例应放入代码围栏，系统只展示示例。
           [[TODO]]
           [done] 已完成步骤简述 | @handle
           [doing] 当前进行中步骤 | @handle
           [todo] 下一步待办与预分配 | @handle
           [[/TODO]]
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

    /// Reads the structured brief for cross-model context handoff.
    func readWorkspaceBrief(at dir: URL, limit: Int?) -> String? {
        let briefURL = dir.appendingPathComponent("notes/BRIEF.md")
        guard let text = try? String(contentsOf: briefURL, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : limit.map { String(trimmed.prefix($0)) } ?? trimmed
    }

    /// Compares and replaces the brief in the same file coordination domain.
    func saveWorkspaceBrief(_ text: String, at dir: URL, replacing previousText: String?) -> FileCardItem? {
        let notesDir = dir.appendingPathComponent("notes", isDirectory: true)
        let briefURL = notesDir.appendingPathComponent("BRIEF.md")
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: notesDir, withIntermediateDirectories: true)
            let current = fm.fileExists(atPath: briefURL.path)
                ? try String(contentsOf: briefURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            guard current == (previousText ?? "") else { return nil }
            try text.write(to: briefURL, atomically: true, encoding: .utf8)
            let size = (try? fm.attributesOfItem(atPath: briefURL.path)[.size] as? Int64) ?? Int64(text.utf8.count)
            return FileCardItem(fileName: "BRIEF.md", relativePath: "notes/BRIEF.md", sizeBytes: size)
        } catch {
            return nil
        }
    }

    func writeWorkspaceTodo(_ items: [TaskTodoItem], at dir: URL) {
        let notesDir = dir.appendingPathComponent("notes", isDirectory: true)
        let todoURL = notesDir.appendingPathComponent("TODO.md")
        let markdown = ControlProtocolParser.formatTodoMarkdown(items)
        try? FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        let existing = try? String(contentsOf: todoURL, encoding: .utf8)
        if existing != markdown {
            try? markdown.write(to: todoURL, atomically: true, encoding: .utf8)
        }
    }

    func deleteWorkspaceTodo(at dir: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("notes/TODO.md"))
    }

    func readWorkspaceTodo(at dir: URL) -> [TaskTodoItem]? {
        let todoURL = dir.appendingPathComponent("notes/TODO.md")
        guard let content = try? String(contentsOf: todoURL, encoding: .utf8) else { return nil }
        let parsed = ControlProtocolParser.parseTodoLines(from: content)
        return parsed.isEmpty ? nil : parsed
    }

    func copyAttachment(_ sourceURL: URL, at dir: URL) -> FileCardItem? {
        let fm = FileManager.default
        // Drag and drop accepts the same plain files as the Open panel.
        // A directory copy would recursively share its entire contents.
        guard sourceURL.isFileURL, sourceURL.host.map({ $0.isEmpty || $0 == "localhost" }) ?? true,
              let values = try? sourceURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, values.isAliasFile != true
        else { return nil }
        let attachmentsDir = dir.appendingPathComponent("attachments", isDirectory: true)
        try? fm.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
        guard let target = try? attachmentsDir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              target.isDirectory == true, target.isSymbolicLink != true else { return nil }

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

    func snapshotFileModificationDates(at dir: URL) -> [String: Date] {
        let fm = FileManager.default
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
            guard let rel = WorkspaceManager.relativePath(of: fileURL, inside: dir) else { continue }
            if ignoredNames.contains(rel) || rel.hasPrefix(".") { continue }
            map[rel] = vals.contentModificationDate ?? .distantPast
        }
        return map
    }

    func detectChangedFiles(at dir: URL, comparedTo before: [String: Date]) -> [FileCardItem] {
        let fm = FileManager.default
        let after = snapshotFileModificationDates(at: dir)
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

    func listVisibleFiles(at dir: URL) -> [String] {
        let root = dir.resolvingSymlinksInPath()
        let key = root.path
        if let cached = fileInventories[key], cached.isCurrent() {
            return cached.paths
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
        return fresh.paths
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
