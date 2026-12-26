import SwiftUI
import GlassCrewCore
import AppKit

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case agents
    case memoryAndSkills
    case storage
    case feedback
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .agents: return "AI 成员"
        case .memoryAndSkills: return "记忆与 Skill"
        case .storage: return "存储与数据"
        case .feedback: return "Bug 反馈"
        case .about: return "关于 CrackCrew"
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .agents: return "person.2"
        case .memoryAndSkills: return "sparkles.rectangle.stack"
        case .storage: return "internaldrive"
        case .feedback: return "ladybug"
        case .about: return "info.circle"
        }
    }
}

/// Native macOS 2-column Settings sheet (ready for open-source distribution).
struct SettingsSheetView: View {
    @ObservedObject var store: OrchestratorStore
    @AppStorage("glasscrew.smoothReplies") private var smoothReplies = true
    @AppStorage("glasscrew.expandLiveProgress") private var expandLiveProgress = true
    @AppStorage("glasscrew.appearance") private var appearanceRaw: String = AppAppearanceMode.system.rawValue
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    @State private var selectedTab: SettingsTab = .general
    @State private var memoryEditor = GlobalMemoryEditor()
    @State private var skillNames: [String] = []
    @State private var showAddAgentSheet = false
    @State private var editingAgent: AgentConfig?
    @State private var showWatchdogSheet = false
    @State private var showFreeDefaultCrew = false
    @State private var showFreeAgentsSection = false
    @State private var zoomedCommunityQR: String? = nil
    @State private var copiedQQGroupNumber = false
    @State private var copiedEnvInfo = false

    private var appearanceMode: AppAppearanceMode {
        AppAppearanceMode(rawValue: appearanceRaw) ?? .system
    }

    var body: some View {
        HStack(spacing: 0) {
            // Left Apple Settings Sidebar
            VStack(alignment: .leading, spacing: 4) {
                Text("设置")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.top, 18)
                    .padding(.bottom, 10)

                ForEach(SettingsTab.allCases) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        selectedTab = tab
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(isSelected ? GlassTheme.appleBlue : GlassTheme.textSecondary)
                                .frame(width: 18)
                            Text(tab.title)
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                .foregroundColor(isSelected ? GlassTheme.textPrimary : GlassTheme.textSecondary)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(isSelected ? GlassTheme.sidebarRowSelectedFill(scheme) : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Text("v\(appVersion)")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundColor(GlassTheme.textTertiary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 14)
            }
            .padding(.horizontal, 10)
            .frame(width: 184)
            .background(AdaptiveSidebarBackdrop(material: .sidebar))
            .overlay(
                Rectangle()
                    .fill(GlassTheme.hairline(scheme))
                    .frame(width: 0.5),
                alignment: .trailing
            )

            // Right Detail Pane
            VStack(spacing: 0) {
                HStack {
                    Text(selectedTab.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(GlassTheme.textSecondary)
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(GlassTheme.subtlePillFill(scheme)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 22)
                .padding(.top, 18)
                .padding(.bottom, 12)

                Rectangle()
                    .fill(GlassTheme.hairlineSubtle(scheme))
                    .frame(height: 0.5)

                Group {
                    switch selectedTab {
                    case .general:
                        generalTab
                    case .agents:
                        agentsTab
                    case .memoryAndSkills:
                        memoryAndSkillsTab
                    case .storage:
                        storageTab
                    case .feedback:
                        feedbackTab
                    case .about:
                        aboutTab
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(GlassTheme.detailCanvasBackground(scheme))
        }
        .frame(width: 720, height: 510)
        .task {
            async let names = store.loadSharedSkillNames()
            await memoryEditor.load(using: store)
            skillNames = await names
        }
        .sheet(isPresented: $showAddAgentSheet) {
            AgentEditorSheet(store: store, editing: nil)
        }
        .sheet(item: $editingAgent) { agent in
            AgentEditorSheet(store: store, editing: agent)
        }
        .sheet(isPresented: $showWatchdogSheet) {
            WatchdogSetupSheet(store: store)
        }
    }

    // MARK: - 1. General Tab

    private var generalTab: some View {
        let metrics = store.currentRoomContextMetrics

        return Form {
            Section("外观") {
                Picker("主题模式", selection: $appearanceRaw) {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Text(mode.displayName).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: appearanceRaw) { _, _ in
                    appearanceMode.applyToApplication()
                }
            }

            Section("回复进度") {
                Toggle("自动展开进行中的步骤气泡", isOn: $expandLiveProgress)
                Toggle("分段显示一次收到的长回复", isOn: $smoothReplies)
                Text("有公开进度时显示最近三步，正文出现后收起。点“显示全文”可跳过过渡。减弱动态效果或使用旁白时直接显示全文。")
                    .font(.system(size: 11.5))
                    .foregroundColor(GlassTheme.textSecondary)
            }

            Section("新建任务默认班底") {
                let enabledAgents = store.agents.filter(\.isEnabled)
                let primaryAgents = enabledAgents.filter { !$0.isFreePoolAgent }
                let freeAgents = enabledAgents.filter { $0.isFreePoolAgent }
                let defaultFreeCount = freeAgents.filter { store.defaultCrewIds.contains($0.id) }.count

                Text("点击左侧「新任务」时，会自动把勾选的成员拉进新群（随时也可在顶栏增减）：")
                    .font(.system(size: 11.5))
                    .foregroundColor(GlassTheme.textSecondary)

                ForEach(primaryAgents) { agent in
                    defaultCrewRow(agent)
                }

                if !freeAgents.isEmpty {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            showFreeDefaultCrew.toggle()
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(GlassTheme.textTertiary)
                                .rotationEffect(.degrees(showFreeDefaultCrew ? 90 : 0))
                                .frame(width: 12)
                            Text("免费模型成员（\(freeAgents.count)）")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(GlassTheme.textSecondary)
                            if defaultFreeCount > 0 {
                                Text("已默认拉入 \(defaultFreeCount) 位")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(GlassTheme.appleBlue)
                            }
                            Spacer()
                            Text(showFreeDefaultCrew ? "收起" : "展开")
                                .font(.system(size: 10.5))
                                .foregroundColor(GlassTheme.textTertiary)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showFreeDefaultCrew {
                        ForEach(freeAgents) { agent in
                            defaultCrewRow(agent)
                                .padding(.leading, 14)
                        }
                    }
                }
            }

            Section("群聊协作") {
                VStack(alignment: .leading, spacing: 4) {
                    Stepper("自动接力最大跳数：\(store.maxAutoHops) 跳", value: $store.maxAutoHops, in: 1...6)
                        .onChange(of: store.maxAutoHops) { _, _ in
                            store.persist()
                        }
                    Text("单次提问后，AI 同事之间通过 [[NEXT]] 自动交接棒的最大连续次数（例如 A → B → C 为 2 跳）。设上限可防互相转派死循环烧额度，到达后自动暂停等你确认继续。")
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("夜间 / 长任务定时监工")
                            .font(.system(size: 13))
                        Text("默认隐式运行，也可以直接在群里用自然语言触发")
                            .font(.system(size: 11))
                            .foregroundColor(GlassTheme.textSecondary)
                    }
                    Spacer()
                    Button(store.currentRoom?.watchdog?.isEnabled == true ? "调整设置（运行中）" : "配置监工…") {
                        showWatchdogSheet = true
                    }
                }
            }

            Section("当前任务上下文") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("当前群估算：约 \(metrics.formattedTokens) tokens · \(metrics.activeMessageCount) 条有效对话")
                            .font(.system(size: 13))
                        Text("超过 12K tokens 或 16 条对话时，输入框上方会显示压缩预览入口，确认后才会调用模型。")
                            .font(.system(size: 11))
                            .foregroundColor(GlassTheme.textSecondary)
                    }
                    Spacer()
                    CompressionButton(store: store, onCommit: { dismiss() }) {
                        if store.isCompressingContext {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("预览压缩")
                        }
                    }
                    .disabled(metrics.activeMessageCount == 0 || store.isCompressingContext)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    // MARK: - 2. AI Members Tab

    private var agentsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("管理本机 CLI 与兼容 API 成员，新增后自动出现在顶部总控与 @ 列表。")
                    .font(.system(size: 12))
                    .foregroundColor(GlassTheme.textSecondary)
                Spacer()
                Button {
                    showAddAgentSheet = true
                } label: {
                    Label("添加 AI", systemImage: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            ScrollViewReader { proxy in
                ScrollView {
                    let primaryAgents = store.agents.filter { !$0.isFreePoolAgent }
                    let freeAgents = store.agents.filter { $0.isFreePoolAgent }

                    VStack(spacing: 10) {
                        ForEach(primaryAgents) { agent in
                            settingsAgentCard(agent)
                        }

                        if !freeAgents.isEmpty {
                            Button {
                                let willExpand = !showFreeAgentsSection
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    showFreeAgentsSection = willExpand
                                }
                                if willExpand {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                                        withAnimation(.easeOut(duration: 0.26)) {
                                            proxy.scrollTo("settingsFreeHeader", anchor: .top)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundColor(GlassTheme.textTertiary)
                                        .rotationEffect(.degrees(showFreeAgentsSection ? 90 : 0))
                                        .frame(width: 12)
                                    Text("内置免费模型成员（\(freeAgents.count)）")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundColor(GlassTheme.textPrimary)
                                    Text("OpenCode · 按需邀请")
                                        .font(.system(size: 11))
                                        .foregroundColor(GlassTheme.textSecondary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(showFreeAgentsSection ? "收起" : "展开")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundColor(showFreeAgentsSection ? GlassTheme.textSecondary : GlassTheme.appleGreen)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(
                                            Capsule().fill(
                                                showFreeAgentsSection
                                                    ? GlassTheme.subtlePillFill(scheme)
                                                    : GlassTheme.appleGreen.opacity(0.13)
                                            )
                                        )
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .adaptiveChatSurface(cornerRadius: 12)
                                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .id("settingsFreeHeader")

                            if showFreeAgentsSection {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("按模型标识分组，免费期、费用、限额和数据政策请以 OpenCode 为准。请勿发送敏感信息。")
                                        .font(.system(size: 10.5))
                                        .foregroundColor(GlassTheme.textTertiary)
                                        .padding(.horizontal, 4)
                                    ForEach(freeAgents) { agent in
                                        settingsAgentCard(agent)
                                    }
                                }
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 18)
                }
            }
        }
    }

    @ViewBuilder
    private func defaultCrewRow(_ agent: AgentConfig) -> some View {
        let isSelected = store.defaultCrewIds.contains(agent.id)
        Button {
            store.toggleDefaultCrewMember(agent.id)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundColor(isSelected ? GlassTheme.appleBlue : GlassTheme.textTertiary)

                ModelBrandAvatarView(agent: agent, fallbackName: agent.name, size: 22)

                Text(agent.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(GlassTheme.textPrimary)

                Text("@\(agent.handle)")
                    .font(.system(size: 11))
                    .foregroundColor(GlassTheme.textTertiary)

                Spacer()
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func settingsAgentCard(_ agent: AgentConfig) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Row 1: Identity on left + Default Crew & Edit controls on right
            HStack(spacing: 10) {
                ModelBrandAvatarView(
                    agent: agent,
                    fallbackName: agent.name,
                    size: 28,
                    isBusy: store.runtimeStates[agent.id]?.isBusy == true
                )

                HStack(spacing: 6) {
                    Text(agent.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)
                        .lineLimit(1)
                    Text("@\(agent.handle)")
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textTertiary)
                        .lineLimit(1)
                    Text(agent.isFreePoolAgent ? "free" : agent.driver.shortBadge)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(agent.isFreePoolAgent ? GlassTheme.appleGreen : GlassTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule().fill(agent.isFreePoolAgent ? GlassTheme.appleGreen.opacity(0.13) : GlassTheme.subtlePillFill(scheme))
                        )
                    if !agent.isEnabled {
                        Text("已停用")
                            .font(.system(size: 10))
                            .foregroundColor(GlassTheme.textTertiary)
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: 8)

                if agent.isEnabled {
                    let isDefault = store.defaultCrewIds.contains(agent.id)
                    Button {
                        store.toggleDefaultCrewMember(agent.id)
                    } label: {
                        Text(isDefault ? "默认入群" : "按需邀请")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(isDefault ? GlassTheme.appleBlue : GlassTheme.textTertiary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(
                                Capsule().fill(isDefault ? GlassTheme.appleBlue.opacity(0.13) : GlassTheme.subtlePillFill(scheme))
                            )
                    }
                    .buttonStyle(.plain)
                    .help("切换新建任务群时是否默认拉入该成员")
                }

                Button("编辑") {
                    editingAgent = agent
                }
                .controlSize(.small)
            }

            // Row 2: Model & Thinking Depth pickers + concise role summary (strictly within card bounds)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    settingsModelPickerMenu(for: agent)
                    settingsEffortPickerMenu(for: agent)
                    Spacer(minLength: 0)
                }

                if agent.driver == .codexCLI {
                    CodexStatusView(store: store, agent: agent)
                } else if agent.needsOpenCodeReview {
                    Label("旧版把此模型归入免费组，现已暂停。请编辑并核对计费方式后再启用。", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !agent.roleSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(agent.roleSummary)
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.leading, 38)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .adaptiveChatSurface(cornerRadius: 12)
    }

    @ViewBuilder
    private func settingsModelPickerMenu(for agent: AgentConfig) -> some View {
        let modelInfo = store.effectiveModelDisplay(for: agent)
        let options = store.modelOptions(for: agent)
        let defaultId = store.defaultModelId(for: agent)
        let isExplicitEmpty = agent.modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canSwitchModels = agent.driver == .agyCLI || agent.driver == .codexCLI || options.count > 1

        if !canSwitchModels {
            Text(modelInfo.shortLabel)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(GlassTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 220, alignment: .leading)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(GlassTheme.subtlePillFill(scheme))
                )
                .help("\(agent.name) 已按当前渠道锁定模型，防止误切导致 API 失效")
        } else {
            Menu {
                Button {
                    store.switchAgentModel(agentId: agent.id, to: "")
                } label: {
                    let defTitle = defaultId.map { "跟随 CLI 默认（\($0)）" } ?? "跟随 CLI 默认"
                    if isExplicitEmpty {
                        Label(defTitle, systemImage: "checkmark")
                    } else {
                        Text(defTitle)
                    }
                }

                if !options.isEmpty {
                    Divider()
                    ForEach(options) { opt in
                        Button {
                            store.switchAgentModel(agentId: agent.id, to: opt.id)
                        } label: {
                            if agent.modelId == opt.id {
                                Label(store.modelMenuLabel(opt, for: agent), systemImage: "checkmark")
                            } else {
                                Text(store.modelMenuLabel(opt, for: agent))
                            }
                        }
                    }
                }

                Divider()
                Button("刷新本机可用模型") {
                    store.refreshModelCatalog(for: agent.driver, binaryOverride: agent.binaryPath, forceRefresh: true)
                }
            } label: {
                HStack(spacing: 3.5) {
                    Text(modelInfo.shortLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(GlassTheme.appleBlue)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 190, alignment: .leading)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(GlassTheme.appleBlue.opacity(0.7))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(GlassTheme.appleBlue.opacity(0.10))
                )
            }
            .menuStyle(.borderlessButton)
            .help("点击切换 \(agent.name) 的模型")
        }
    }

    @ViewBuilder
    private func settingsEffortPickerMenu(for agent: AgentConfig) -> some View {
        let levels = store.supportedReasoningEfforts(for: agent.driver, modelId: agent.modelId)
        if !levels.isEmpty {
            let effortInfo = store.effectiveReasoningEffortDisplay(for: agent)
            let isExplicitEmpty = (agent.reasoningEffort ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            Menu {
                Button {
                    store.switchAgentReasoningEffort(agentId: agent.id, to: "")
                } label: {
                    let defLabel = effortInfo.isDefault && !effortInfo.rawLevel.isEmpty
                        ? "跟随默认（\(ModelCatalogService.effortDisplayName(effortInfo.rawLevel))）"
                        : "跟随 CLI 默认"
                    if isExplicitEmpty {
                        Label(defLabel, systemImage: "checkmark")
                    } else {
                        Text(defLabel)
                    }
                }

                Divider()

                ForEach(levels, id: \.self) { lvl in
                    Button {
                        store.switchAgentReasoningEffort(agentId: agent.id, to: lvl)
                    } label: {
                        let title = ModelCatalogService.effortDisplayName(lvl)
                        if agent.reasoningEffort == lvl {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "brain")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)
                    Text(effortInfo.shortLabel.replacingOccurrences(of: " (默认)", with: ""))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textTertiary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(GlassTheme.subtlePillFill(scheme))
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: false)
            .help("点击切换 \(agent.name) 思考深度（当前：\(effortInfo.shortLabel)）")
        }
    }

    // MARK: - 3. Memory & Shared Skills Tab

    private var memoryAndSkillsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("全局长期记忆 (MEMORY.md)")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)
                    Spacer()
                    Button {
                        Task { _ = await memoryEditor.save(using: store) }
                    } label: {
                        Text("保存并同步全员")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.canModifyData || !memoryEditor.canSave)
                }

                GlobalMemoryEditorStatus(editor: memoryEditor) {
                    Task { await memoryEditor.load(using: store, force: true) }
                }
                TextEditor(text: $memoryEditor.text)
                    .disabled(!store.canModifyData || !memoryEditor.canEdit)
                    .font(.system(size: 12.5))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(height: 170)
                    .adaptiveChatSurface(cornerRadius: 10)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("共享 Skill 库（\(skillNames.count) 个）")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)
                    Spacer()
                    Button("刷新") { refreshSkillsAsync() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundColor(GlassTheme.textSecondary)

                    Button("打开目录") {
                        store.openSharedSkillsFolder()
                    }
                    .controlSize(.small)
                }

                if skillNames.isEmpty {
                    Text("将任意包含 SKILL.md 的技能目录放入 ~/CrackCrew/Skills/，所有任务中的 agy、codex、opencode 将自动共享生效。")
                        .font(.system(size: 11.5))
                        .foregroundColor(GlassTheme.textSecondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .adaptiveChatSurface(cornerRadius: 10)
                } else {
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(skillNames, id: \.self) { skill in
                                HStack {
                                    Image(systemName: "sparkles")
                                        .font(.system(size: 11))
                                        .foregroundColor(GlassTheme.appleBlue)
                                    Text(skill)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundColor(GlassTheme.textPrimary)
                                    Spacer()
                                    Text("全员已挂载")
                                        .font(.system(size: 10.5))
                                        .foregroundColor(GlassTheme.appleGreen)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                            }
                        }
                    }
                    .frame(maxHeight: 120)
                    .adaptiveChatSurface(cornerRadius: 10)
                }
            }

            Spacer()
        }
        .padding(20)
    }

    // MARK: - 4. Storage & Data Tab

    private var storageTab: some View {
        Form {
            CredentialCleanupSection(store: store)
            Section("本地优先工作区") {
                LabeledContent("总数据目录") {
                    Text("~/CrackCrew/")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(GlassTheme.textSecondary)
                }
                LabeledContent("任务群总数") {
                    Text("\(store.rooms.count) 个独立子目录")
                        .foregroundColor(GlassTheme.textSecondary)
                }
                LabeledContent("共享 Skill 数量") {
                    Text("\(skillNames.count) 个")
                        .foregroundColor(GlassTheme.textSecondary)
                }
                HStack {
                    Button("打开总工作区目录") {
                        store.openWorkspaceRootFolder()
                    }
                    Button("打开当前任务目录") {
                        store.openCurrentRoomFolder()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    // MARK: - 5. Bug Feedback Tab

    private static let qqGroupNumber = "1135123492"
    private static let githubIssuesURL = URL(string: "https://github.com/CrackerLab/CrackCrew/issues")!

    private var feedbackTab: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 16) {
                // Header card
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("问题排查与使用反馈")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(GlassTheme.textPrimary)
                        Text("遇到报错、卡顿或有新点子，欢迎扫码进群直接反馈，或在 GitHub 提交 Issue。")
                            .font(.system(size: 11.5))
                            .foregroundColor(GlassTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button {
                        NSWorkspace.shared.open(Self.githubIssuesURL)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 11, weight: .medium))
                            Text("GitHub Issues")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundColor(GlassTheme.appleBlue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(GlassTheme.appleBlue.opacity(0.11))
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .adaptiveChatSurface(cornerRadius: 12)

                // Stylized QQ & WeChat feedback QR cards
                HStack(spacing: 14) {
                    feedbackQRCard(
                        id: "qr_qq",
                        title: "QQ 反馈群",
                        accent: GlassTheme.appleBlue,
                        badgeSymbol: "person.2.fill",
                        hint: "QQ 扫码进入 CrackCrew 反馈群",
                        copyableText: Self.qqGroupNumber,
                        copyLabel: "群号 \(Self.qqGroupNumber)"
                    )

                    feedbackQRCard(
                        id: "qr_wechat",
                        title: "微信反馈群",
                        accent: Color(red: 0.03, green: 0.68, blue: 0.35),
                        badgeSymbol: "message.fill",
                        hint: "微信扫码进入 CrackCrew 反馈群",
                        copyableText: nil,
                        copyLabel: "微信扫码进群"
                    )
                }

                // One-click copy environment info helper
                HStack(spacing: 10) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 12))
                        .foregroundColor(GlassTheme.textTertiary)
                    Text("反馈时附带版本与系统信息（v\(appVersion) · Build \(appBuild)）可帮助更快复现定位。")
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textSecondary)
                        .lineLimit(2)
                    Spacer(minLength: 6)
                    Button {
                        copyEnvironmentInfo()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedEnvInfo ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10, weight: .semibold))
                            Text(copiedEnvInfo ? "已复制" : "复制环境信息")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundColor(copiedEnvInfo ? .green : GlassTheme.textPrimary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            Capsule()
                                .fill(copiedEnvInfo ? Color.green.opacity(0.12) : GlassTheme.subtlePillFill(scheme))
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .adaptiveChatSurface(cornerRadius: 11)
            }
            .frame(maxWidth: 472)
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
        }
    }

    @ViewBuilder
    private func feedbackQRCard(
        id: String,
        title: String,
        accent: Color,
        badgeSymbol: String,
        hint: String,
        copyableText: String?,
        copyLabel: String
    ) -> some View {
        let isZoomed = Binding<Bool>(
            get: { zoomedCommunityQR == id },
            set: { zoomedCommunityQR = $0 ? id : nil }
        )

        VStack(spacing: 10) {
            Button {
                zoomedCommunityQR = id
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white)
                        .shadow(color: accent.opacity(scheme == .dark ? 0.24 : 0.12), radius: 10, x: 0, y: 4)

                    if let qrImage = loadCommunityQRImage(named: id) {
                        Image(nsImage: qrImage)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .padding(6)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else {
                        Image(systemName: "qrcode")
                            .font(.system(size: 46, weight: .light))
                            .foregroundColor(accent.opacity(0.6))
                    }
                }
                .frame(width: 144, height: 144)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(accent.opacity(0.22), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("点击放大 \(title) 二维码")
            .popover(isPresented: isZoomed, arrowEdge: .top) {
                VStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: badgeSymbol)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(accent)
                        Text(title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(GlassTheme.textPrimary)
                    }

                    if let qrImage = loadCommunityQRImage(named: id) {
                        Image(nsImage: qrImage)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 224, height: 224)
                            .padding(6)
                            .background(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(Color.white)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(accent.opacity(0.22), lineWidth: 1)
                            )
                    }

                    Text(hint)
                        .font(.system(size: 11.5))
                        .foregroundColor(GlassTheme.textSecondary)

                    if let copyText = copyableText {
                        Button {
                            copyQQGroupNumber(copyText)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: copiedQQGroupNumber ? "checkmark.circle.fill" : "doc.on.doc")
                                    .font(.system(size: 11, weight: .medium))
                                Text(copiedQQGroupNumber ? "已复制群号 \(copyText)" : "复制群号 \(copyText)")
                                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                            }
                            .foregroundColor(copiedQQGroupNumber ? .green : accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill((copiedQQGroupNumber ? Color.green : accent).opacity(0.12))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }

            VStack(spacing: 5) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(accent)
                        .frame(width: 6.5, height: 6.5)
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)
                }

                if let copyText = copyableText {
                    Button {
                        copyQQGroupNumber(copyText)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedQQGroupNumber ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(copiedQQGroupNumber ? "已复制群号" : copyLabel)
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        }
                        .foregroundColor(copiedQQGroupNumber ? .green : accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule()
                                .fill((copiedQQGroupNumber ? Color.green : accent).opacity(0.10))
                        )
                    }
                    .buttonStyle(.plain)
                    .help("点击复制 QQ 群号 \(copyText)")
                } else {
                    Text(copyLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule()
                                .fill(accent.opacity(0.10))
                        )
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .padding(.horizontal, 12)
        .adaptiveChatSurface(cornerRadius: 14)
    }

    private func loadCommunityQRImage(named name: String) -> NSImage? {
        if let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Community"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        let devURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/Community/\(name).png")
        return NSImage(contentsOf: devURL)
    }

    private func copyQQGroupNumber(_ number: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(number, forType: .string)
        copiedQQGroupNumber = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            copiedQQGroupNumber = false
        }
    }

    private func copyEnvironmentInfo() {
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let info = "CrackCrew v\(appVersion) (Build \(appBuild)) | macOS \(osVer)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(info, forType: .string)
        copiedEnvInfo = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            copiedEnvInfo = false
        }
    }

    // MARK: - 6. About Tab

    private var aboutTab: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 10)

            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 84, height: 84)
                .shadow(color: GlassTheme.glassShadow(scheme), radius: 12, x: 0, y: 6)

            VStack(spacing: 4) {
                Text("CrackCrew")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)
                Text("版本 \(appVersion) (Build \(appBuild))")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundColor(GlassTheme.textSecondary)
            }

            Text("面向 macOS 的轻量原生多模型 CLI 群聊工作台。\n共享本地文档与长期记忆，零 Electron。")
                .font(.system(size: 12.5))
                .foregroundColor(GlassTheme.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.horizontal, 36)

            VStack(spacing: 6) {
                HStack {
                    Text("开源协议")
                        .foregroundColor(GlassTheme.textSecondary)
                    Spacer()
                    Text("MIT License")
                        .foregroundColor(GlassTheme.textPrimary)
                }
                Divider()
                HStack {
                    Text("底层驱动")
                        .foregroundColor(GlassTheme.textSecondary)
                    Spacer()
                    Text("Antigravity · Codex · OpenCode · OpenAI API")
                        .foregroundColor(GlassTheme.textPrimary)
                }
                Divider()
                HStack {
                    Text("作者 / 维护")
                        .foregroundColor(GlassTheme.textSecondary)
                    Spacer()
                    Text("Cracker & CrackCrew Contributors")
                        .foregroundColor(GlassTheme.textPrimary)
                }
            }
            .font(.system(size: 12))
            .padding(14)
            .frame(maxWidth: 400)
            .adaptiveChatSurface(cornerRadius: 12)

            Spacer()
        }
        .padding(.horizontal, 20)
    }

    // MARK: - Helpers

    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.2.0"
    }

    private var appBuild: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "2"
    }

    private func refreshSkillsAsync() {
        Task { skillNames = await store.loadSharedSkillNames() }
    }

}

private struct CredentialCleanupSection: View {
    @ObservedObject var store: OrchestratorStore
    @State private var plan: CredentialPreview?
    @State private var notice: String?
    @State private var busy = false
    @State private var confirm = false

    var body: some View {
        Section("旧版成员凭据") {
            HStack {
                Button("检查旧配置") { perform(nil) }
                if busy { ProgressView().controlSize(.small) }
                if let plan {
                    Text("state.json 中有 \(plan.count) 个非空密钥字段")
                    Spacer()
                    if plan.count > 0 || plan.canRestore {
                        Button(plan.canRestore ? "撤销清理…" : "清理旧字段…") { confirm = true }
                            .disabled(!store.canModifyData)
                    }
                }
            }
            .disabled(busy)
            Text(notice ?? "检查只显示数量。清理前会验证当前配置并加密备份旧文件，恢复密钥保存在本机钥匙串。不会清理其他备份。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .alert(plan?.canRestore == true ? "恢复旧版配置？" : "清理旧版密钥字段？", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            if let plan {
                Button(plan.canRestore ? "恢复旧文件" : "备份并清理", role: .destructive) { perform(plan) }
            }
        } message: {
            Text(plan?.canRestore == true
                 ? "旧版 state.json 将重新包含明文密钥。当前成员和聊天记录保持不变。"
                 : "将清空旧版 state.json 中的 \(plan?.count ?? 0) 个非空密钥字段。工作区会保留加密副本，撤销需要本机钥匙串。")
        }
    }

    private func perform(_ confirmed: CredentialPreview?) {
        guard !busy else { return }
        busy = true
        notice = nil
        plan = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                if let confirmed {
                    try await store.updateLegacyCredentials(confirmed, restore: confirmed.canRestore)
                    notice = confirmed.canRestore ? "旧版配置已恢复，其中包含明文密钥。" : "旧版密钥字段已清空，工作区内保留了加密副本。"
                }
                plan = try await store.previewLegacyCredentials()
            } catch {
                notice = error.localizedDescription
            }
        }
    }
}
