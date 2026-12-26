import SwiftUI
import GlassCrewCore

// MARK: - Add / Edit AI Colleague Sheet

struct AgentEditorSheet: View {
    @ObservedObject var store: OrchestratorStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    @State private var draft: AgentConfig
    @State private var confirmRemoval = false
    @State private var deletingMember = false

    private var hasSavedCredential: Bool {
        store.agents.contains { $0.id == draft.id && $0.driver == .openAIAPI && !$0.apiKey.isEmpty }
    }
    let isNew: Bool

    init(store: OrchestratorStore, editing: AgentConfig? = nil) {
        self.store = store
        if let existing = editing {
            _draft = State(initialValue: existing)
            self.isNew = false
        } else {
            _draft = State(initialValue: AgentConfig(
                id: "ai-\(String(UUID().uuidString.prefix(6)).lowercased())",
                name: "",
                handle: "",
                roleSummary: "通用分析 · 方案补充",
                driver: .opencodeCLI,
                binaryPath: "",
                modelId: "",
                apiBaseURL: "https://api.minimax.chat/v1",
                apiKey: "",
                customCommandTemplate: "",
                accent: .indigo,
                canBeOrchestrator: true,
                isEnabled: true
            ))
            self.isNew = true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(isNew ? "添加 AI 成员" : "编辑 AI 成员")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundColor(GlassTheme.textSecondary)
            }

            Form {
                Section("基础信息") {
                    TextField("显示名称（如 MiniMax / Claude）", text: $draft.name)
                    TextField("@代号（英文或拼音，如 minimax）", text: $draft.handle)
                    TextField("专长描述（供总控协作参考）", text: $draft.roleSummary)

                    Picker("标识色", selection: $draft.accent) {
                        ForEach(AgentAccent.allCases) { accent in
                            HStack(spacing: 6) {
                                Circle().fill(accent.color).frame(width: 7, height: 7)
                                Text(accent.displayName)
                            }.tag(accent)
                        }
                    }

                    Toggle("允许作为顶栏总控切换", isOn: $draft.canBeOrchestrator)
                    Toggle("启用该成员", isOn: $draft.isEnabled)
                }

                Section("接入方式") {
                    Picker("驱动", selection: $draft.driver) {
                        ForEach(DriverType.allCases) { d in
                            Text(d.displayName).tag(d)
                        }
                    }

                    if draft.driver.isMonitoredByQuotaView {
                        Label("原生 CLI 通道，QuotaView 可自动识别实时进度与配额。", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundColor(GlassTheme.appleGreen)
                    } else if draft.driver == .openAIAPI {
                        Label("直连 API 通道；若希望接入 QuotaView 监控，可选 OpenCode CLI。", systemImage: "info.circle")
                            .font(.system(size: 11.5))
                            .foregroundColor(GlassTheme.textSecondary)
                    }

                    if draft.driver != .customCLI {
                        let options = store.modelOptions(for: draft, allowAllIfUnscoped: isNew)
                        let defaultId = store.defaultModelId(for: draft)
                        HStack(spacing: 8) {
                            Text("快捷选模型")
                                .font(.system(size: 12.5))
                                .foregroundColor(GlassTheme.textSecondary)
                            Spacer()
                            Menu {
                                Button {
                                    draft.modelId = ""
                                } label: {
                                    let defTitle = defaultId.map { "跟随 CLI 默认（\($0)）" } ?? "跟随 CLI 默认"
                                    if draft.modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        Label(defTitle, systemImage: "checkmark")
                                    } else {
                                        Text(defTitle)
                                    }
                                }

                                if !options.isEmpty {
                                    let regularOpts = options.filter { draft.driver != .opencodeCLI || !AgentConfig.isOpenCodeFreeModel($0.id) }
                                    let freeOpts = options.filter { draft.driver == .opencodeCLI && AgentConfig.isOpenCodeFreeModel($0.id) }

                                    if !regularOpts.isEmpty {
                                        Divider()
                                        ForEach(regularOpts) { opt in
                                            Button {
                                                draft.modelId = opt.id
                                            } label: {
                                                if draft.modelId == opt.id {
                                                    Label(store.modelMenuLabel(opt, for: draft), systemImage: "checkmark")
                                                } else {
                                                    Text(store.modelMenuLabel(opt, for: draft))
                                                }
                                            }
                                        }
                                    }

                                    if !freeOpts.isEmpty {
                                        Divider()
                                        Menu("免费模型（\(freeOpts.count)）") {
                                            ForEach(freeOpts) { opt in
                                                Button {
                                                    draft.modelId = opt.id
                                                } label: {
                                                    if draft.modelId == opt.id {
                                                        Label(store.modelMenuLabel(opt, for: draft), systemImage: "checkmark")
                                                    } else {
                                                        Text(store.modelMenuLabel(opt, for: draft))
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }

                                Divider()
                                Button("刷新本机可用模型") {
                                    store.refreshModelCatalog(for: draft.driver, binaryOverride: draft.binaryPath, forceRefresh: true)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(
                                        draft.modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                            ? (defaultId.map { "\(store.friendlyModelLabel(for: $0, driver: draft.driver)) (默认)" } ?? "跟随 CLI 默认")
                                            : store.friendlyModelLabel(for: draft.modelId, driver: draft.driver)
                                    )
                                    .font(.system(size: 12))
                                    .foregroundColor(GlassTheme.textPrimary)
                                    .lineLimit(1)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundColor(GlassTheme.textTertiary)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(GlassTheme.subtlePillFill(scheme))
                                )
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }

                    TextField(modelPlaceholder, text: $draft.modelId)
                    if draft.isFreeBuiltin == true && !draft.isFreePoolAgent {
                        Label(draft.driver == .opencodeCLI && draft.modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              ? "CLI 默认模型可能计费。启用前请核对默认模型，保存后改为手动管理。"
                              : "此模型可能计费。请确认后再启用，变更模型或启用后改为手动管理。",
                              systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if draft.driver == .opencodeCLI && draft.modelId.hasPrefix("opencode/") {
                        Text(draft.isFreePoolAgent ? "按模型标识归入免费组，免费期和限额请以 OpenCode 为准。" : "此模型可能计费，请核对 OpenCode 的价格和账户设置。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    let supportedEfforts = store.supportedReasoningEfforts(for: draft.driver, modelId: draft.modelId)
                    if !supportedEfforts.isEmpty {
                        let currentEffort = (draft.reasoningEffort ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        HStack(spacing: 8) {
                            Text("思考深度")
                                .font(.system(size: 12.5))
                                .foregroundColor(GlassTheme.textSecondary)
                            Spacer()
                            Menu {
                                Button {
                                    draft.reasoningEffort = nil
                                } label: {
                                    if currentEffort.isEmpty {
                                        Label("跟随 CLI 默认", systemImage: "checkmark")
                                    } else {
                                        Text("跟随 CLI 默认")
                                    }
                                }
                                Divider()
                                ForEach(supportedEfforts, id: \.self) { lvl in
                                    Button {
                                        draft.reasoningEffort = lvl
                                    } label: {
                                        let title = ModelCatalogService.effortDisplayName(lvl)
                                        if currentEffort == lvl {
                                            Label(title, systemImage: "checkmark")
                                        } else {
                                            Text(title)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "brain")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundColor(GlassTheme.textSecondary)
                                    Text(currentEffort.isEmpty ? "跟随 CLI 默认" : ModelCatalogService.effortDisplayName(currentEffort))
                                        .font(.system(size: 12))
                                        .foregroundColor(GlassTheme.textPrimary)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundColor(GlassTheme.textTertiary)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(GlassTheme.subtlePillFill(scheme))
                                )
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }

                    if draft.driver == .openAIAPI {
                        TextField("API Base URL（如 https://api.deepseek.com/v1）", text: $draft.apiBaseURL)
                        SecureField("API Key（sk-...）", text: $draft.apiKey)
                        Text("更换接口地址后请重新填写密钥。切换到其他驱动并保存会移除此成员的钥匙串凭据。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if draft.driver == .customCLI {
                        TextField("命令模板（使用 {{prompt}} 占位）", text: $draft.customCommandTemplate)
                        Toggle("将逐行 JSON 解析为事件", isOn: Binding(
                            get: { draft.customJSONEvents == true },
                            set: { draft.customJSONEvents = $0 }
                        ))
                        .help("默认随输出显示正文，保留空行、缩进和普通 JSON。只在命令输出逐行事件时开启。")
                    } else {
                        TextField("自定义 CLI 路径（留空自动探测）", text: $draft.binaryPath)
                        if draft.driver == .codexCLI {
                            CodexStatusView(store: store, agent: draft, editing: true)
                            if !draft.binaryPath.isEmpty {
                                Button("清空路径，改用自动探测") { draft.binaryPath = "" }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            HStack {
                if !isNew {
                    Button("移除成员", role: .destructive) {
                        if hasSavedCredential {
                            deletingMember = true
                            confirmRemoval = true
                        } else {
                            store.deleteAgent(draft.id)
                            dismiss()
                        }
                    }
                }
                Spacer()
                Button {
                    if hasSavedCredential && (draft.driver != .openAIAPI || draft.apiKey.isEmpty) {
                        deletingMember = false
                        confirmRemoval = true
                    } else { saveDraft() }
                } label: {
                    Text(isNew ? "加入群聊" : "保存")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
                }
                .buttonStyle(.plain)
                .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1.0)
            }
        }
        .padding(22)
        .frame(width: 500, height: 550)
        .background(GlassTheme.sheetBackground(scheme))
        .onAppear {
            store.refreshModelCatalog(for: draft.driver, binaryOverride: draft.binaryPath)
        }
        .alert("移除此成员的钥匙串凭据？", isPresented: $confirmRemoval) {
            Button("取消", role: .cancel) {}
            Button(deletingMember ? "移除成员和凭据" : "保存并移除凭据", role: .destructive) {
                if deletingMember {
                    store.deleteAgent(draft.id)
                    dismiss()
                } else { saveDraft() }
            }
        } message: {
            Text("此操作会移除本机保存的 API 密钥。再次使用该接口需要重新填写。")
        }
        .onChange(of: draft.apiBaseURL) { _, _ in
            if draft.driver == .openAIAPI { draft.apiKey = "" }
        }
        .onChange(of: draft.driver) { _, newDriver in
            if newDriver != .openAIAPI { draft.apiKey = "" }
            store.refreshModelCatalog(for: newDriver, binaryOverride: draft.binaryPath)
        }
    }

    private func saveDraft() {
        var clean = draft
        clean.name = clean.name.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.handle = clean.handle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "@", with: "")
            .lowercased()
        if clean.handle.isEmpty {
            clean.handle = clean.name.lowercased().replacingOccurrences(of: " ", with: "")
        }
        guard !clean.name.isEmpty else { return }
        store.saveAgent(clean)
        dismiss()
    }

    private var modelPlaceholder: String {
        switch draft.driver {
        case .agyCLI: return "模型 ID（如 gemini-4-neon-high，留空用默认）"
        case .codexCLI: return "模型 ID（留空使用 Codex 默认模型）"
        case .opencodeCLI: return "模型 ID（如 deepseek/deepseek-chat，留空用默认）"
        case .customCLI: return "备注模型名（可选）"
        case .openAIAPI: return "Model ID（如 MiniMax-M4 / deepseek-chat）"
        }
    }
}

// MARK: - Watchdog Quick Setup Sheet

struct WatchdogSetupSheet: View {
    @ObservedObject var store: OrchestratorStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    @State private var targetId: String = "neon"
    @State private var supervisorId: String = "gpt"
    @State private var intervalMinutes: Int = 60
    @State private var maxRestarts: Int = 3
    @State private var goalText: String = ""
    @State private var localFirst = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 8) {
                    Circle()
                        .fill(GlassTheme.appleOrange)
                        .frame(width: 7, height: 7)
                    Text("定时监工")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)
                }
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundColor(GlassTheme.textSecondary)
            }

            Text("开启后将按设定周期让监工以只读模式审阅进度；仅在确认卡死或死循环时保留快照并干净重启。也可以直接在对话中自然表述开启。")
                .font(.system(size: 12))
                .foregroundColor(GlassTheme.textSecondary)
                .lineSpacing(2.5)

            Form {
                let candidates = store.currentRoomMembers.isEmpty
                    ? store.agents.filter { $0.isEnabled && !$0.isFreePoolAgent }
                    : store.currentRoomMembers
                Picker("执行者", selection: $targetId) {
                    ForEach(candidates) { a in
                        Text("\(a.name) (@\(a.handle))").tag(a.id)
                    }
                }
                Picker("监工", selection: $supervisorId) {
                    ForEach(candidates) { a in
                        Text("\(a.name) (@\(a.handle))").tag(a.id)
                    }
                }
                Picker("巡检间隔", selection: $intervalMinutes) {
                    Text("每 1 分钟（测试）").tag(1)
                    Text("每 15 分钟").tag(15)
                    Text("每 30 分钟").tag(30)
                    Text("每 1 小时（推荐）").tag(60)
                    Text("每 2 小时").tag(120)
                }
                Stepper("最大自动重启：\(maxRestarts) 次", value: $maxRestarts, in: 1...10)
                Toggle("先检查本机活动，异常时交给模型复核", isOn: $localFirst)
                TextField("任务目标（供监工判断是否偏离）", text: $goalText, axis: .vertical)
                    .lineLimit(2...4)
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            HStack {
                Text("已内置防休眠锁 · 夜间请插电不合盖")
                    .font(.system(size: 11))
                    .foregroundColor(GlassTheme.textTertiary)
                Spacer()
                Button {
                    guard let room = store.currentRoom else { return }
                    let goal = goalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? (room.messages.last(where: { $0.senderType == .user })?.content ?? room.title)
                        : goalText
                    store.startWatchdog(
                        roomId: room.id,
                        targetAgentId: targetId,
                        supervisorAgentId: supervisorId,
                        intervalMinutes: intervalMinutes,
                        maxRestarts: maxRestarts,
                        goal: goal,
                        localFirst: localFirst
                    )
                    dismiss()
                } label: {
                    Text("启动监工")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
                }
                .buttonStyle(.plain)
                .disabled(targetId == supervisorId)
                .opacity(targetId == supervisorId ? 0.45 : 1.0)
            }
        }
        .padding(22)
        .frame(width: 480, height: 420)
        .background(GlassTheme.sheetBackground(scheme))
        .onAppear {
            if let existing = store.currentRoom?.watchdog {
                targetId = existing.targetAgentId
                supervisorId = existing.supervisorAgentId
                intervalMinutes = existing.intervalMinutes
                maxRestarts = existing.maxRestarts
                goalText = existing.originalGoal
                localFirst = existing.localFirst ?? false
            } else {
                let enabled = store.agents.filter(\.isEnabled)
                targetId = enabled.first?.id ?? "neon"
                supervisorId = enabled.dropFirst().first?.id ?? "gpt"
                goalText = store.currentRoom?.messages.last(where: { $0.senderType == .user })?.content ?? ""
            }
        }
    }
}

// MARK: - Global Memory & Shared Skills Sheet

struct MemoryAndSkillsSheet: View {
    @ObservedObject var store: OrchestratorStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    @State private var memoryEditor = GlobalMemoryEditor()
    @State private var skillNames: [String] = []
    @State private var selectedTab: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("", selection: $selectedTab) {
                    Text("全局记忆").tag(0)
                    Text("共享 Skill (\(skillNames.count))").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 260)

                Spacer()

                Button("关闭") { dismiss() }
                    .buttonStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundColor(GlassTheme.textSecondary)
            }

            if selectedTab == 0 {
                Text("这里的个人偏好、称呼与常用背景会自动同步给所有任务中的全部 AI 成员。")
                    .font(.system(size: 12))
                    .foregroundColor(GlassTheme.textSecondary)

                GlobalMemoryEditorStatus(editor: memoryEditor) {
                    Task { await memoryEditor.load(using: store, force: true) }
                }
                TextEditor(text: $memoryEditor.text)
                    .disabled(!store.canModifyData || !memoryEditor.canEdit)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .adaptiveChatSurface(cornerRadius: 12)

                HStack {
                    Spacer()
                    Button {
                        Task {
                            if await memoryEditor.save(using: store) { dismiss() }
                        }
                    } label: {
                        Text("保存并同步")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.canModifyData || !memoryEditor.canSave)
                }
            } else {
                Text("把任意包含 SKILL.md 的技能目录放入共享库，Neon、GPT、DeepSeek 会自动共享生效。")
                    .font(.system(size: 12))
                    .foregroundColor(GlassTheme.textSecondary)

                if skillNames.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "tray")
                            .font(.system(size: 24, weight: .light))
                            .foregroundColor(GlassTheme.textTertiary)
                        Text("暂无共享 Skill")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(GlassTheme.textSecondary)
                        Text("打开目录并放入包含 SKILL.md 的文件夹即可生效")
                            .font(.system(size: 11.5))
                            .foregroundColor(GlassTheme.textTertiary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .adaptiveChatSurface(cornerRadius: 12)
                } else {
                    List(skillNames, id: \.self) { skill in
                        HStack {
                            Image(systemName: "sparkles")
                                .font(.system(size: 12))
                                .foregroundColor(GlassTheme.appleBlue)
                            Text(skill)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(GlassTheme.textPrimary)
                            Spacer()
                            Text("全员共享")
                                .font(.system(size: 11))
                                .foregroundColor(GlassTheme.appleGreen)
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .adaptiveChatSurface(cornerRadius: 12)
                }

                HStack {
                    Button("刷新") {
                        refreshSkillsAsync()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(GlassTheme.textSecondary)

                    Spacer()

                    Button {
                        store.openSharedSkillsFolder()
                    } label: {
                        Label("打开共享 Skill 目录", systemImage: "folder")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(22)
        .frame(width: 540, height: 440)
        .background(GlassTheme.sheetBackground(scheme))
        .task {
            async let names = store.loadSharedSkillNames()
            await memoryEditor.load(using: store)
            skillNames = await names
        }
    }

    private func refreshSkillsAsync() {
        Task { skillNames = await store.loadSharedSkillNames() }
    }

}
