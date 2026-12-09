import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let glassCrewOpenWatchdogSheet = Notification.Name("glassCrewOpenWatchdogSheet")
    static let glassCrewOpenSettingsSheet = Notification.Name("glassCrewOpenSettingsSheet")
    static let glassCrewOpenAddAgentSheet = Notification.Name("glassCrewOpenAddAgentSheet")
    static let glassCrewToggleGalaxyView = Notification.Name("glassCrewToggleGalaxyView")
    static let glassCrewToggleUsageView = Notification.Name("glassCrewToggleUsageView")
}

struct MainWindowView: View {
    @ObservedObject var store: OrchestratorStore
    @AppStorage("glasscrew.appearance") private var appearanceRaw: String = AppAppearanceMode.system.rawValue
    @Environment(\.colorScheme) private var scheme

    @State private var sidebarVisible = true
    @State private var inputText = ""
    @State private var followsLatest = true
    @State private var savedChatAnchors: [UUID: UUID] = [:]
    @State private var visibleChatAnchor: UUID?
    @State private var historyLimits: [UUID: Int] = [:]
    @State private var isDropTargeted = false

    @State private var showOrchestratorPicker = false
    @State private var showGroupMembersPopover = false
    @State private var showNewTaskCrewPopover = false
    @State private var customNewTaskIds: Set<String> = []
    @State private var showFreeInvitableMembers = false
    @State private var showFreeNewTaskMembers = false
    @State private var showPermissionPopover = false
    @State private var showGalaxyView = false
    @State private var showUsageView = false
    @State private var isTodoCardExpanded = false
    @State private var topChromeHeight: CGFloat = 54
    @State private var mentionSelectedIndex = 0
    @State private var mentionDismissedAtText: String?

    @State private var showAddAgentSheet = false
    @State private var editingAgent: AgentConfig?
    @State private var showWatchdogSheet = false
    @State private var showSettingsSheet = false

    private var appearanceMode: AppAppearanceMode {
        AppAppearanceMode(rawValue: appearanceRaw) ?? .system
    }

    private var activeOrchestratorName: String {
        store.activeOrchestrator?.name ?? "总控"
    }

    private var trimmedInput: String {
        inputText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var activeMentionQuery: String? {
        if mentionDismissedAtText == inputText { return nil }
        guard let atIdx = inputText.lastIndex(of: "@") else { return nil }
        let after = String(inputText[inputText.index(after: atIdx)...])
        if after.contains(" ") || after.contains("\n") { return nil }
        if atIdx > inputText.startIndex {
            let prev = inputText[inputText.index(before: atIdx)]
            // Only ignore ASCII alphanumeric prefixes (e.g. email@domain.com); allow CJK characters like "让@"
            if prev.isASCII && (prev.isLetter || prev.isNumber) { return nil }
        }
        return after.lowercased()
    }

    private var mentionCandidates: [AgentConfig] {
        guard let q = activeMentionQuery else { return [] }
        let roomCrew = store.currentRoomMembers
        if q.isEmpty { return roomCrew }
        return roomCrew.filter {
            $0.handle.lowercased().contains(q) || $0.name.lowercased().contains(q)
        }
    }

    var body: some View {
        ZStack {
            // Authentic Apple macOS layout:
            // Left: native translucent .sidebar vibrancy | Right: clean solid adaptive Light/Dark canvas
            // Floating controls ONLY use Liquid Glass on top of the solid canvas!
            HStack(spacing: 0) {
                if sidebarVisible {
                    sidebarPanel
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }

                if showUsageView {
                    UsageDashboardView(
                        store: store,
                        onClose: {
                            withAnimation(.easeOut(duration: 0.22)) {
                                showUsageView = false
                            }
                        },
                        onJumpToRoom: { roomId in
                            store.selectRoom(roomId)
                            withAnimation(.easeOut(duration: 0.22)) {
                                showUsageView = false
                                showGalaxyView = false
                            }
                        }
                    )
                    .transition(.opacity)
                } else if showGalaxyView {
                    GalaxyView(
                        store: store,
                        onJumpToRoom: { roomId in
                            store.selectRoom(roomId)
                            withAnimation(.easeOut(duration: 0.22)) {
                                showGalaxyView = false
                                showUsageView = false
                            }
                        },
                        onClose: {
                            withAnimation(.easeOut(duration: 0.22)) {
                                showGalaxyView = false
                            }
                        }
                    )
                    .transition(.opacity)
                } else {
                    detailCanvas
                        .background(GlassTheme.detailCanvasBackground(scheme).ignoresSafeArea())
                        .transition(.opacity)
                }
            }
            .ignoresSafeArea(.container, edges: .top)

            // Drag & Drop Liquid Glass Overlay
            if isDropTargeted {
                ZStack {
                    Color(white: scheme == .dark ? 0.0 : 1.0, opacity: 0.35)
                    VStack(spacing: 10) {
                        Image(systemName: "doc.badge.plus")
                            .font(.system(size: 32, weight: .light))
                            .foregroundColor(GlassTheme.textPrimary)
                        Text("松开添加到当前任务共享区")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(GlassTheme.textPrimary)
                        Text("群内所有 AI 成员立即可读")
                            .font(.system(size: 12))
                            .foregroundColor(GlassTheme.textSecondary)
                    }
                    .padding(.horizontal, 36)
                    .padding(.vertical, 28)
                    .liquidGlassCard(cornerRadius: 24, interactive: false)
                }
                .ignoresSafeArea()
                .transition(.opacity)
            }

            // Whisper-quiet floating toast
            if let toast = store.toastMessage {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(GlassTheme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .liquidGlassCapsule(interactive: false)
                        .padding(.bottom, 82)
                }
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.18), value: isDropTargeted)
        .animation(.easeInOut(duration: 0.2), value: store.toastMessage)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
        .onChange(of: inputText) { _, newValue in
            if mentionDismissedAtText != newValue {
                mentionDismissedAtText = nil
            }
            if mentionSelectedIndex >= mentionCandidates.count {
                mentionSelectedIndex = 0
            }
        }
        .onAppear {
            appearanceMode.applyToApplication()
        }
        .onChange(of: appearanceRaw) { _, _ in
            appearanceMode.applyToApplication()
        }
        .onChange(of: store.selectedRoomId) { _, _ in
            isTodoCardExpanded = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .glassCrewOpenWatchdogSheet)) { _ in
            showWatchdogSheet = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .glassCrewOpenSettingsSheet)) { _ in
            showSettingsSheet = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .glassCrewOpenAddAgentSheet)) { _ in
            showAddAgentSheet = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .glassCrewToggleGalaxyView)) { _ in
            withAnimation(.easeOut(duration: 0.22)) {
                showUsageView = false
                showGalaxyView.toggle()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .glassCrewToggleUsageView)) { _ in
            withAnimation(.easeOut(duration: 0.22)) {
                showGalaxyView = false
                showUsageView.toggle()
            }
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
        .sheet(isPresented: $showSettingsSheet) {
            SettingsSheetView(store: store)
        }
        .preferredColorScheme(appearanceMode.colorScheme)
    }

    // MARK: - Detail Canvas (Solid Apple Surface + Floating Liquid Glass Top & Bottom Chrome)

    private var detailCanvas: some View {
        Group {
            if let room = store.currentRoom, room.messages.isEmpty {
                emptyCanvasView(for: room)
            } else {
                chatTimeline
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 6) {
                topFloatingHUDBar
                    .padding(.horizontal, 18)
                    .padding(.top, 11)
                    .padding(.bottom, 4)

                // Implicit Dynamic Island Review Pill & Watchdog HUD (0px height when idle)
                WatchdogBannerView(store: store)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                topChromeHeight = max(47, newHeight)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomComposerArea
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 16)
        }
        .overlay(alignment: .topTrailing) {
            if let room = store.currentRoom, let todos = room.todos, !todos.isEmpty {
                FloatingTodoOverlayView(
                    roomId: room.id,
                    todos: todos,
                    store: store,
                    isExpanded: $isTodoCardExpanded
                )
                .padding(.top, max(54, topChromeHeight + 6))
                .padding(.trailing, 18)
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topTrailing)))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: store.currentRoom?.todos?.isEmpty == false)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: topChromeHeight)
    }

    // MARK: - Left Collapsible Sidebar (Native macOS Adaptive Sidebar Vibrancy)

    private var sidebarPanel: some View {
        VStack(spacing: 10) {
            // Split New Task Capsule: Left = instant default crew (<1ms); Right chevron = pick preset or custom crew!
            HStack(spacing: 0) {
                Button {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                        showGalaxyView = false
                        showUsageView = false
                        _ = store.createNewRoom(title: "新任务", seedWelcome: false)
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 12, weight: .medium))
                        Text("新任务")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                    }
                    .foregroundColor(GlassTheme.textPrimary)
                    .padding(.leading, 12)
                    .padding(.trailing, 6)
                    .frame(height: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("使用默认班底立即新建任务群")

                Rectangle()
                    .fill(GlassTheme.hairline(scheme))
                    .frame(width: 0.5, height: 15)

                Button {
                    customNewTaskIds = []
                    showFreeNewTaskMembers = false
                    showNewTaskCrewPopover.toggle()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textSecondary)
                        .frame(width: 28, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("选择群成员组合新建任务")
                .popover(isPresented: $showNewTaskCrewPopover, arrowEdge: .bottom) {
                    newTaskCrewPopover
                }
            }
            .frame(height: 32)
            .liquidGlassCapsule(interactive: true)
            .padding(.horizontal, 12)
            .padding(.top, 48)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(store.rooms) { room in
                        SidebarRoomRow(
                            room: room,
                            isSelected: !showGalaxyView && !showUsageView && room.id == store.selectedRoomId,
                            isRunning: store.isRoomBusy(room.id),
                            hasWatchdog: room.watchdog?.isEnabled == true,
                            timeLabel: shortDate(room.updatedAt),
                            onSelect: {
                                showGalaxyView = false
                                showUsageView = false
                                store.selectRoom(room.id)
                            },
                            onOpenFolder: {
                                NSWorkspace.shared.open(WorkspaceManager.shared.roomDirectory(for: room))
                            },
                            onDelete: {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    store.deleteRoom(room)
                                }
                            }
                        )
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 2)
            }

            Spacer(minLength: 4)

            VStack(spacing: 2) {
                Rectangle()
                    .fill(GlassTheme.hairlineSubtle(scheme))
                    .frame(height: 0.5)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)

                // Usage & Cache Analytics entry (⌘U) — placed directly above Galaxy Memory Map!
                Button {
                    withAnimation(.easeOut(duration: 0.22)) {
                        showGalaxyView = false
                        showUsageView.toggle()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "chart.bar.xaxis")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(showUsageView ? GlassTheme.appleBlue : GlassTheme.textSecondary)
                        Text("用量统计")
                            .font(.system(size: 12.5, weight: showUsageView ? .semibold : .regular))
                            .foregroundColor(showUsageView ? GlassTheme.textPrimary : GlassTheme.textSecondary)
                        Spacer()
                        if store.todayTotalTokens > 0 {
                            Text(UsageDashboardView.formatCompactTokens(store.todayTotalTokens))
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundColor(GlassTheme.textTertiary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(showUsageView ? GlassTheme.sidebarRowSelectedFill(scheme) : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
                .help("查看各模型与任务对话的 Token 用量及缓存命中率（⌘U）")

                // Galaxy RAG Memory Map entry (⌘G)
                Button {
                    withAnimation(.easeOut(duration: 0.22)) {
                        showUsageView = false
                        showGalaxyView.toggle()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(showGalaxyView ? GlassTheme.appleBlue : GlassTheme.textSecondary)
                        Text("记忆星图")
                            .font(.system(size: 12.5, weight: showGalaxyView ? .semibold : .regular))
                            .foregroundColor(showGalaxyView ? GlassTheme.textPrimary : GlassTheme.textSecondary)
                        Spacer()
                        if store.galaxySnapshot.nodes.count > 0 {
                            Text("\(store.galaxySnapshot.nodes.count)")
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundColor(GlassTheme.textTertiary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(showGalaxyView ? GlassTheme.sidebarRowSelectedFill(scheme) : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
                .help("打开银河记忆与文档检索星图（⌘G）")

                Button {
                    showSettingsSheet = true
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("设置")
                            .font(.system(size: 12.5, weight: .regular))
                        Spacer()
                    }
                    .foregroundColor(GlassTheme.textSecondary)
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.bottom, 14)
                .help("打开设置（通用、外观、AI 成员、记忆与 Skill、关于）")
            }
        }
        .frame(width: 222)
        .background(AdaptiveSidebarBackdrop(material: .sidebar).ignoresSafeArea())
        .overlay(
            Rectangle()
                .fill(GlassTheme.hairline(scheme))
                .frame(width: 0.5),
            alignment: .trailing
        )
    }

    // MARK: - Top Floating Liquid Glass HUD Bar (Left-aligned "总控" + Right iMessage Group Avatars)

    private var topFloatingHUDBar: some View {
        let currentOrch = store.activeOrchestrator
        let orchBusy = currentOrch.map { store.runtimeStates[$0.id]?.isBusy == true } ?? false
        let roomCrew = store.currentRoomMembers

        return GlassGroup(spacing: 10) {
            HStack(spacing: 12) {
                // Far-Left: Sidebar toggle
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        sidebarVisible.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)
                        .frame(width: 32, height: 32)
                        .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .help(sidebarVisible ? "收起任务栏" : "展开任务栏")
                .padding(.leading, sidebarVisible ? 0 : 74)

                // Left-of-center: "总控" + Single Active Orchestrator Dropdown Pill
                HStack(spacing: 6) {
                    Text("总控")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)

                    Button {
                        showOrchestratorPicker.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            ModelBrandAvatarView(
                                agent: currentOrch,
                                fallbackName: activeOrchestratorName,
                                size: 18,
                                isBusy: orchBusy
                            )

                            Text(activeOrchestratorName)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(GlassTheme.textPrimary)
                                .lineLimit(1)

                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(GlassTheme.textTertiary)
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .help(currentOrch.map { "当前总控：\($0.name) · \(store.effectiveModelDisplay(for: $0).shortLabel)（点击切换）" } ?? "点击展开列表切换当前总控")
                    .popover(isPresented: $showOrchestratorPicker, arrowEdge: .bottom) {
                        orchestratorDropdownList
                    }
                }

                Spacer(minLength: 10)

                // Right-side: Crisp Anti-Aliased iMessage Cutout Avatar Stack + Quick "+" Button
                Button {
                    showGroupMembersPopover.toggle()
                } label: {
                    HStack(spacing: 7) {
                        IMessageCutoutAvatarStack(
                            members: roomCrew,
                            busyIds: Set(roomCrew.filter { store.runtimeStates[$0.id]?.isBusy == true }.map(\.id))
                        )

                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(GlassTheme.textSecondary)
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(GlassTheme.subtlePillFill(scheme)))
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, 6)
                    .frame(height: 32)
                    .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .help("查看本群成员（\(roomCrew.count) 位）或邀请新成员")
                .popover(isPresented: $showGroupMembersPopover, arrowEdge: .bottom) {
                    groupMembersPopover
                }

                // Far-Right: Ultra-Clean Utility Pill (Only Folder, plus Undo when reversible changes exist)
                HStack(spacing: 2) {
                    if store.canUndoCurrentRoom {
                        Button {
                            store.undoLastRoundInCurrentRoom()
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(GlassTheme.textSecondary)
                                .frame(width: 28, height: 28)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("撤回上一轮文件改动")
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                    }

                    Button {
                        store.openCurrentRoomFolder()
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(GlassTheme.textSecondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("在访达中打开当前任务文件夹")
                }
                .padding(.horizontal, 4)
                .frame(height: 32)
                .liquidGlassCapsule(interactive: false)
                .animation(.spring(response: 0.25, dampingFraction: 0.85), value: store.canUndoCurrentRoom)
            }
        }
    }

    // MARK: - iMessage-Style Group Members Popover (View / Remove / Invite)

    private var groupMembersPopover: some View {
        let room = store.currentRoom
        let roomCrew = store.members(in: room)
        let invitable = store.nonMembers(in: room)
        let currentOrchId = store.activeOrchestrator?.id

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("本群成员")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)
                Spacer()
                Button {
                    store.refreshModelCatalogsInBackground(forceRefresh: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(GlassTheme.textTertiary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("刷新本机 CLI 可用模型清单")
                Text("\(roomCrew.count) 位在群")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundColor(GlassTheme.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 5) {
                        ForEach(roomCrew) { member in
                        let modelInfo = store.effectiveModelDisplay(for: member)
                        HStack(spacing: 9) {
                            IMessageAvatarCircle(
                                agent: member,
                                isBusy: store.runtimeStates[member.id]?.isBusy == true,
                                isOrchestrator: member.id == currentOrchId,
                                ringColor: .clear,
                                size: 28
                            )

                            VStack(alignment: .leading, spacing: 2.5) {
                                HStack(spacing: 5) {
                                    Text(member.name)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundColor(GlassTheme.textPrimary)
                                        .lineLimit(1)
                                    if member.id == currentOrchId {
                                        Text("总控")
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundColor(GlassTheme.appleBlue)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(GlassTheme.appleBlue.opacity(0.14)))
                                    }
                                }

                                // 1-Click Inline Model + Thinking Depth Switcher Pills
                                HStack(spacing: 5) {
                                    memberModelPickerMenu(for: member, displayLabel: modelInfo.shortLabel)
                                    memberEffortPickerMenu(for: member)
                                }
                            }

                            Spacer(minLength: 4)

                            if roomCrew.count > 1, let rId = room?.id {
                                Button {
                                    store.removeMember(member.id, from: rId)
                                } label: {
                                    Text("移出")
                                        .font(.system(size: 10.5))
                                        .foregroundColor(GlassTheme.textTertiary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                    }

                    if !invitable.isEmpty {
                        let primaryInvitable = invitable.filter { !$0.isFreePoolAgent }
                        let freeInvitable = invitable.filter { $0.isFreePoolAgent }

                        Divider()
                            .padding(.vertical, 4)
                            .padding(.horizontal, 6)

                        if !primaryInvitable.isEmpty {
                            HStack {
                                Text("可邀请加入")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(GlassTheme.textSecondary)
                                Spacer()
                            }
                            .padding(.horizontal, 8)

                            ForEach(primaryInvitable) { candidate in
                                invitableMemberRow(candidate, roomId: room?.id)
                            }
                        }

                        if !freeInvitable.isEmpty {
                            Button {
                                let willExpand = !showFreeInvitableMembers
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    showFreeInvitableMembers = willExpand
                                }
                                if willExpand {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                                        withAnimation(.easeOut(duration: 0.24)) {
                                            proxy.scrollTo("groupFreeHeader", anchor: .top)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundColor(GlassTheme.textTertiary)
                                        .rotationEffect(.degrees(showFreeInvitableMembers ? 90 : 0))
                                        .frame(width: 10)
                                    Text("免费模型成员")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(GlassTheme.textSecondary)
                                    Text("(\(freeInvitable.count))")
                                        .font(.system(size: 10.5).monospacedDigit())
                                        .foregroundColor(GlassTheme.textTertiary)
                                    Spacer()
                                    Text(showFreeInvitableMembers ? "收起" : "0 费用")
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundColor(showFreeInvitableMembers ? GlassTheme.textSecondary : GlassTheme.appleGreen)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(
                                            Capsule().fill(
                                                showFreeInvitableMembers
                                                    ? GlassTheme.subtlePillFill(scheme)
                                                    : GlassTheme.appleGreen.opacity(0.12)
                                            )
                                        )
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(GlassTheme.subtlePillFill(scheme).opacity(0.65))
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .id("groupFreeHeader")

                            if showFreeInvitableMembers {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("实时同步自本机 OpenCode 免费池 · 限流与数据政策以官方当时为准，涉密内容请用主力模型")
                                        .font(.system(size: 9.5))
                                        .foregroundColor(GlassTheme.textTertiary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                    ForEach(freeInvitable) { candidate in
                                        invitableMemberRow(candidate, roomId: room?.id)
                                    }
                                }
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 320)
            }

            Divider()
                .padding(.horizontal, 6)

            Button {
                showGroupMembersPopover = false
                showAddAgentSheet = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "person.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                    Text("新增 AI 成员到通讯录…")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                }
                .foregroundColor(GlassTheme.appleBlue)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.bottom, 4)
        }
        .padding(8)
        .frame(width: 380)
    }

    @ViewBuilder
    private func invitableMemberRow(_ candidate: AgentConfig, roomId: UUID?) -> some View {
        HStack(spacing: 9) {
            IMessageAvatarCircle(
                agent: candidate,
                isBusy: false,
                isOrchestrator: false,
                ringColor: .clear,
                size: 26
            )
            .opacity(0.82)

            VStack(alignment: .leading, spacing: 1) {
                Text(candidate.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(GlassTheme.textPrimary)
                    .lineLimit(1)
                Text("@\(candidate.handle) · \(candidate.roleSummary)")
                    .font(.system(size: 10))
                    .foregroundColor(GlassTheme.textTertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if let rId = roomId {
                Button {
                    store.addMember(candidate.id, to: rId)
                } label: {
                    Text("拉入群")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func memberEffortPickerMenu(for member: AgentConfig) -> some View {
        let levels = store.supportedReasoningEfforts(for: member.driver, modelId: member.modelId)
        if !levels.isEmpty {
            let effortInfo = store.effectiveReasoningEffortDisplay(for: member)
            let isExplicitEmpty = (member.reasoningEffort ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            Menu {
                Button {
                    store.switchAgentReasoningEffort(agentId: member.id, to: "")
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
                        store.switchAgentReasoningEffort(agentId: member.id, to: lvl)
                    } label: {
                        let title = ModelCatalogService.effortDisplayName(lvl)
                        if member.reasoningEffort == lvl {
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
                        .foregroundColor(isExplicitEmpty ? GlassTheme.textTertiary : GlassTheme.appleBlue)
                    Text(effortInfo.shortLabel.replacingOccurrences(of: " (默认)", with: ""))
                        .font(.system(size: 10, weight: isExplicitEmpty ? .regular : .medium))
                        .foregroundColor(isExplicitEmpty ? GlassTheme.textSecondary : GlassTheme.appleBlue)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textTertiary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isExplicitEmpty ? GlassTheme.subtlePillFill(scheme) : GlassTheme.appleBlue.opacity(0.11))
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: false)
            .help("切换 \(member.name) 思考深度（当前：\(effortInfo.shortLabel)）")
        }
    }

    @ViewBuilder
    private func memberModelPickerMenu(for member: AgentConfig, displayLabel: String) -> some View {
        let options = store.modelOptions(for: member)
        let defaultId = store.defaultModelId(for: member)
        let isExplicitEmpty = member.modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canSwitchModels = member.driver == .agyCLI || member.driver == .codexCLI || options.count > 1

        if !canSwitchModels {
            Text(displayLabel)
                .font(.system(size: 10.5, weight: .regular))
                .foregroundColor(GlassTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(GlassTheme.subtlePillFill(scheme))
                )
                .help("\(member.name) 当前固定使用 \(displayLabel)（已锁定同通道防误切；如需更换请在成员编辑中修改）")
        } else {
            Menu {
                Button {
                    store.switchAgentModel(agentId: member.id, to: "")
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
                            store.switchAgentModel(agentId: member.id, to: opt.id)
                        } label: {
                            if member.modelId == opt.id {
                                Label(opt.displayName, systemImage: "checkmark")
                            } else {
                                Text(opt.displayName)
                            }
                        }
                    }
                }

                Divider()

                Button("刷新可用模型列表") {
                    store.refreshModelCatalog(for: member.driver, binaryOverride: member.binaryPath, forceRefresh: true)
                }

                Button("自定义模型 ID…") {
                    showGroupMembersPopover = false
                    editingAgent = member
                }
            } label: {
                HStack(spacing: 4) {
                    Text(displayLabel)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundColor(GlassTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(GlassTheme.textTertiary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(GlassTheme.subtlePillFill(scheme))
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: false)
            .help("点击切换 \(member.name) 当前使用的模型（\(member.driver.shortBadge)）")
        }
    }

    // MARK: - Scrollable Vertical Orchestrator Picker Popover

    private var orchestratorDropdownList: some View {
        let enabledAgents = store.currentRoomMembers

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("选择本群总控")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(GlassTheme.textSecondary)
                Spacer()
                Text("\(enabledAgents.count) 位可用")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundColor(GlassTheme.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 3) {
                    ForEach(enabledAgents) { agent in
                        let isSelected = agent.id == store.activeOrchestrator?.id
                        let isBusy = store.runtimeStates[agent.id]?.isBusy == true
                        let modelLabel = store.effectiveModelDisplay(for: agent).shortLabel
                        OrchestratorPickerRow(
                            agent: agent,
                            modelLabel: modelLabel,
                            isSelected: isSelected,
                            isBusy: isBusy,
                            onSelect: {
                                store.selectOrchestrator(agent.id)
                                showOrchestratorPicker = false
                            },
                            onEdit: {
                                showOrchestratorPicker = false
                                editingAgent = agent
                            }
                        )
                    }
                }
                .padding(.horizontal, 4)
            }
            .frame(maxHeight: 240)

            Divider()
                .padding(.horizontal, 6)

            Button {
                showOrchestratorPicker = false
                showAddAgentSheet = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 12.5, weight: .medium))
                    Text("添加新 AI 成员…")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                }
                .foregroundColor(GlassTheme.appleBlue)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.bottom, 4)
        }
        .padding(8)
        .frame(width: 288)
    }

    // MARK: - Serene Apple Empty Canvas

    private func emptyCanvasView(for room: TaskRoom) -> some View {
        VStack(spacing: 14) {
            Spacer()

            AppleTriadEmblem()
                .padding(.bottom, 2)

            Text(room.title == "新任务" || room.title == "欢迎工作台" ? "开始新任务" : room.title)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(GlassTheme.textPrimary)

            Text("直接输入将由总控 \(activeOrchestratorName) 统筹，键入 @ 可随时指定协作")
                .font(.system(size: 12.5))
                .foregroundColor(GlassTheme.textSecondary)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }

    // MARK: - Chat Timeline

    @ViewBuilder
    private var chatTimeline: some View {
        ScrollViewReader { proxy in
            let scroll = ScrollView {
                LazyVStack(spacing: 16) {
                    if let room = store.currentRoom {
                        let limit = historyLimits[room.id, default: 160]
                        let messages = room.messages.suffix(limit)
                        if messages.count < room.messages.count {
                            Button("加载更早消息") {
                                let anchor = messages.first?.id
                                historyLimits[room.id] = limit + 160
                                if let anchor { DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) } }
                            }
                            .buttonStyle(.borderless)
                        }
                        ForEach(messages) { msg in
                            let agent = store.agents.first { $0.id == msg.agentId }
                            let isOrchestrator = msg.agentId == store.activeOrchestrator?.id
                            Group {
                                if msg.isStreaming, let live = store.liveMessage(for: msg.id) {
                                    LiveMessageBubble(live: live, agent: agent, isOrchestrator: isOrchestrator,
                                                      onOpenFile: store.openFileCard) {
                                        if followsLatest { scrollToBottom(proxy: proxy, animated: false) }
                                    }
                                } else {
                                    MessageBubbleView(message: msg, agent: agent, isOrchestrator: isOrchestrator,
                                                      onOpenFile: store.openFileCard)
                                }
                            }
                            .id(msg.id)
                        }
                    }
                }
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.top, 16)
                .padding(.bottom, 16)
                .scrollTargetLayout()
            }
            .defaultScrollAnchor(.bottom)
            .scrollPosition(id: $visibleChatAnchor, anchor: .top)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY < 100
            } action: { _, nearBottom in
                followsLatest = nearBottom
            }
            .onAppear {
                DispatchQueue.main.async {
                    scrollToBottom(proxy: proxy, animated: false)
                }
            }
            .onChange(of: store.selectedRoomId) { old, new in
                if let old { savedChatAnchors[old] = followsLatest ? nil : visibleChatAnchor }
                let anchor = new.flatMap { savedChatAnchors[$0] }
                followsLatest = anchor == nil
                DispatchQueue.main.async {
                    if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                    else { scrollToBottom(proxy: proxy, animated: false) }
                }
            }
            .onChange(of: store.currentRoom?.messages.count) { _, _ in
                if followsLatest { scrollToBottom(proxy: proxy) }
            }

            scroll
                .mask(timelineEdgeFadeMask)
                .overlay(alignment: .bottomTrailing) {
                    if !followsLatest {
                        Button {
                            followsLatest = true
                            scrollToBottom(proxy: proxy)
                        } label: {
                            Label("回到最新", systemImage: "arrow.down")
                        }
                        .padding(.trailing, 18)
                        .padding(.bottom, 12)
                    }
                }
        }
    }

    private var timelineEdgeFadeMask: some View {
        GeometryReader { geo in
            let h = max(1, geo.size.height)
            let topClearEnd = min(0.25, 44.0 / h)
            let topOpaqueStart = min(0.35, 66.0 / h)
            let bottomOpaqueEnd = max(0.65, (h - 76.0) / h)
            let bottomClearStart = max(0.75, (h - 54.0) / h)

            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .clear, location: topClearEnd),
                    .init(color: .black, location: topOpaqueStart),
                    .init(color: .black, location: bottomOpaqueEnd),
                    .init(color: .clear, location: bottomClearStart),
                    .init(color: .clear, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool = true) {
        guard let lastId = store.currentRoom?.messages.last?.id else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo(lastId, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(lastId, anchor: .bottom)
        }
    }

    // MARK: - Floating Liquid Glass Composer (Zero Permanent @ Chips + Implicit Context Pill)

    private var bottomComposerArea: some View {
        let contextMetrics = store.currentRoomContextMetrics
        let showContextPill = contextMetrics.shouldSurfaceHint || store.isCompressingContext

        return VStack(alignment: .leading, spacing: 8) {
            // Implicit Context Compression Micro-Pill: 0px hidden on short chats; surfaces only when context grows heavy
            if showContextPill && mentionCandidates.isEmpty {
                HStack {
                    Spacer()
                    Button {
                        store.compressCurrentRoomContext()
                    } label: {
                        HStack(spacing: 6) {
                            if store.isCompressingContext {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.75)
                                Text("正在压缩上下文…")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(GlassTheme.textSecondary)
                            } else {
                                Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundColor(GlassTheme.textSecondary)
                                Text("上下文约 \(contextMetrics.formattedTokens)")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundColor(GlassTheme.textSecondary)
                                Text("·")
                                    .foregroundColor(GlassTheme.textTertiary)
                                Text("一键压缩")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(GlassTheme.appleBlue)
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isCompressingContext)
                    .help("将历史对话总结写入 notes/BRIEF.md 并重置各成员长会话")
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if !mentionCandidates.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(mentionCandidates.enumerated()), id: \.element.id) { idx, agent in
                        let isHighlighted = idx == min(mentionSelectedIndex, mentionCandidates.count - 1)
                        Button {
                            insertMention(agent)
                        } label: {
                            HStack(spacing: 9) {
                                ModelBrandAvatarView(agent: agent, fallbackName: agent.name, size: 20)

                                Text(agent.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(GlassTheme.textPrimary)

                                Text("@\(agent.handle)")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(GlassTheme.textTertiary)

                                Spacer(minLength: 10)

                                Text(agent.roleSummary)
                                    .font(.system(size: 11))
                                    .foregroundColor(GlassTheme.textTertiary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isHighlighted ? GlassTheme.sidebarRowSelectedFill(scheme) : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            if hovering { mentionSelectedIndex = idx }
                        }
                    }
                }
                .padding(6)
                .frame(maxWidth: 460)
                .liquidGlassCard(cornerRadius: 16, interactive: false)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    pickFilesToAttach()
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("添加参考文件到当前任务共享区")

                TextField(
                    "给总控 \(activeOrchestratorName) 发消息，或键入 @ 指定协作",
                    text: $inputText,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .foregroundColor(GlassTheme.textPrimary)
                .lineLimit(1...6)
                .padding(.vertical, 7)
                .onKeyPress(.upArrow) {
                    guard !mentionCandidates.isEmpty else { return .ignored }
                    mentionSelectedIndex = (mentionSelectedIndex - 1 + mentionCandidates.count) % mentionCandidates.count
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    guard !mentionCandidates.isEmpty else { return .ignored }
                    mentionSelectedIndex = (mentionSelectedIndex + 1) % mentionCandidates.count
                    return .handled
                }
                .onKeyPress(.tab) {
                    guard !mentionCandidates.isEmpty else { return .ignored }
                    let safeIdx = min(max(0, mentionSelectedIndex), mentionCandidates.count - 1)
                    insertMention(mentionCandidates[safeIdx])
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard !mentionCandidates.isEmpty else { return .ignored }
                    mentionDismissedAtText = inputText
                    return .handled
                }
                .onSubmit {
                    if !mentionCandidates.isEmpty {
                        let safeIdx = min(max(0, mentionSelectedIndex), mentionCandidates.count - 1)
                        insertMention(mentionCandidates[safeIdx])
                    } else {
                        submitInput()
                    }
                }

                if store.anyAgentBusyInCurrentRoom {
                    Button {
                        store.stopCurrentRoomRuns()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9))
                            Text("停止")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundColor(GlassTheme.appleRed)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(GlassTheme.appleRed.opacity(0.14))
                                .overlay(Capsule().strokeBorder(GlassTheme.appleRed.opacity(0.26), lineWidth: 0.5))
                        )
                    }
                    .buttonStyle(.plain)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                }

                // Subtle 3-Tier Sandbox & Permission Mode Pill (Safe / Auto / Turbo)
                Button {
                    showPermissionPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.permissionMode.iconName)
                            .font(.system(size: 10.5, weight: .medium))
                        Text(store.permissionMode.shortTitle)
                            .font(.system(size: 11, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .opacity(0.65)
                    }
                    .foregroundColor(permissionTintColor(store.permissionMode))
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(
                        Capsule().fill(
                            store.permissionMode == .turbo
                                ? GlassTheme.appleOrange.opacity(scheme == .dark ? 0.16 : 0.12)
                                : GlassTheme.subtlePillFill(scheme)
                        )
                    )
                }
                .buttonStyle(.plain)
                .padding(.bottom, 2)
                .help("切换执行权限与安全沙盒（\(store.permissionMode.badgeSubtitle)）")
                .popover(isPresented: $showPermissionPopover, arrowEdge: .top) {
                    permissionModePopover
                }

                Button {
                    submitInput()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(trimmedInput.isEmpty ? GlassTheme.textTertiary : .white)
                        .frame(width: 30, height: 30)
                        .background(
                            Circle().fill(
                                trimmedInput.isEmpty
                                    ? GlassTheme.subtlePillFill(scheme)
                                    : GlassTheme.userBubbleBlue(scheme)
                            )
                        )
                }
                .buttonStyle(.plain)
                .disabled(trimmedInput.isEmpty)
                .padding(.bottom, 1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .liquidGlassCard(cornerRadius: 24, interactive: false)
        }
        .frame(maxWidth: 760)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: mentionCandidates.count)
    }

    // MARK: - Split New Task Crew Picker Popover (Presets + Custom Member Selection)

    private var newTaskCrewPopover: some View {
        let enabled = store.agents.filter(\.isEnabled)
        let primaryEnabled = enabled.filter { !$0.isFreePoolAgent }
        let freeEnabled = enabled.filter { $0.isFreePoolAgent }
        let selectedFreeCount = freeEnabled.filter { customNewTaskIds.contains($0.id) }.count
        let hasNeon = primaryEnabled.contains(where: { $0.id == "neon" })
        let hasGPT = primaryEnabled.contains(where: { $0.id == "gpt" })
        let hasDeepSeek = primaryEnabled.contains(where: { $0.id == "deepseek" })

        return VStack(alignment: .leading, spacing: 8) {
            Text("按组合快速开群")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(GlassTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.top, 4)

            VStack(spacing: 3) {
                presetRow(title: "默认班底", subtitle: "使用设置里的默认成员", ids: store.defaultCrewIds)
                if primaryEnabled.count > 1 {
                    presetRow(title: "主力全员", subtitle: "全部 \(primaryEnabled.count) 位主力成员", ids: primaryEnabled.map(\.id))
                }
                if hasNeon && hasGPT {
                    presetRow(title: "双核审稿", subtitle: "Neon + GPT 6.2", ids: ["neon", "gpt"])
                }
                if hasNeon && hasDeepSeek {
                    presetRow(title: "轻量快跑", subtitle: "Neon + DeepSeek", ids: ["neon", "deepseek"])
                }
            }

            Divider().padding(.horizontal, 6)

            HStack {
                Text("自定义勾选本群成员")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(GlassTheme.textSecondary)
                Spacer()
                if !customNewTaskIds.isEmpty {
                    Button("清空") {
                        customNewTaskIds.removeAll()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundColor(GlassTheme.textTertiary)
                }
            }
            .padding(.horizontal, 8)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 3) {
                        ForEach(primaryEnabled) { agent in
                            newTaskMemberCheckboxRow(agent)
                        }

                        if !freeEnabled.isEmpty {
                            Button {
                                let willExpand = !showFreeNewTaskMembers
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    showFreeNewTaskMembers = willExpand
                                }
                                if willExpand {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                                        withAnimation(.easeOut(duration: 0.24)) {
                                            proxy.scrollTo("newTaskFreeHeader", anchor: .top)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundColor(GlassTheme.textTertiary)
                                        .rotationEffect(.degrees(showFreeNewTaskMembers ? 90 : 0))
                                        .frame(width: 10)
                                    Text("免费模型成员（\(freeEnabled.count)）")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(GlassTheme.textSecondary)
                                    Spacer()
                                    if selectedFreeCount > 0 {
                                        Text("已选 \(selectedFreeCount)")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundColor(GlassTheme.appleBlue)
                                    } else {
                                        Text(showFreeNewTaskMembers ? "收起" : "展开")
                                            .font(.system(size: 10))
                                            .foregroundColor(GlassTheme.textTertiary)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(GlassTheme.subtlePillFill(scheme).opacity(0.65))
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .id("newTaskFreeHeader")

                            if showFreeNewTaskMembers {
                                VStack(spacing: 2) {
                                    ForEach(freeEnabled) { agent in
                                        newTaskMemberCheckboxRow(agent)
                                    }
                                }
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                        }
                    }
                }
                .frame(maxHeight: 230)
            }

            Button {
                let ordered = enabled.map(\.id).filter { customNewTaskIds.contains($0) }
                showNewTaskCrewPopover = false
                showGalaxyView = false
                showUsageView = false
                _ = store.createNewRoom(title: "新任务", seedWelcome: false, customMemberIds: ordered)
            } label: {
                Text(customNewTaskIds.isEmpty ? "请勾选要拉入的成员" : "按所选成员创建（\(customNewTaskIds.count) 位）")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
            }
            .buttonStyle(.plain)
            .disabled(customNewTaskIds.isEmpty)
            .opacity(customNewTaskIds.isEmpty ? 0.45 : 1.0)
            .padding(.top, 2)
        }
        .padding(10)
        .frame(width: 276)
    }

    @ViewBuilder
    private func newTaskMemberCheckboxRow(_ agent: AgentConfig) -> some View {
        let checked = customNewTaskIds.contains(agent.id)
        Button {
            if checked {
                customNewTaskIds.remove(agent.id)
            } else {
                customNewTaskIds.insert(agent.id)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 13))
                    .foregroundColor(checked ? GlassTheme.appleBlue : GlassTheme.textTertiary)
                Text(agent.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(GlassTheme.textPrimary)
                    .lineLimit(1)
                Text("@\(agent.handle)")
                    .font(.system(size: 10.5))
                    .foregroundColor(GlassTheme.textTertiary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func presetRow(title: String, subtitle: String, ids: [String]) -> some View {
        Button {
            showNewTaskCrewPopover = false
            showGalaxyView = false
            showUsageView = false
            _ = store.createNewRoom(title: "新任务", seedWelcome: false, customMemberIds: ids)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(GlassTheme.textPrimary)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundColor(GlassTheme.textSecondary)
                }
                Spacer()
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(GlassTheme.textTertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(GlassTheme.subtlePillFill(scheme))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3-Tier Sandbox & Permission Mode Popover

    private func permissionTintColor(_ mode: ExecutionPermissionMode) -> Color {
        switch mode {
        case .safe: return GlassTheme.textSecondary
        case .auto: return GlassTheme.appleBlue
        case .turbo: return GlassTheme.appleOrange
        }
    }

    private var permissionModePopover: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("执行权限与安全沙盒")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(GlassTheme.textPrimary)
                .padding(.horizontal, 8)
                .padding(.top, 4)

            ForEach(ExecutionPermissionMode.allCases) { mode in
                let isSelected = store.permissionMode == mode
                Button {
                    store.selectPermissionMode(mode)
                    showPermissionPopover = false
                } label: {
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: mode.iconName)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(permissionTintColor(mode))
                            .frame(width: 20)
                            .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(mode.shortTitle)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundColor(GlassTheme.textPrimary)
                                Text(mode.badgeSubtitle)
                                    .font(.system(size: 10.5))
                                    .foregroundColor(GlassTheme.textTertiary)
                            }
                            Text(mode.description)
                                .font(.system(size: 11))
                                .foregroundColor(GlassTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 4)

                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(GlassTheme.appleBlue)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isSelected ? GlassTheme.sidebarRowSelectedFill(scheme) : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            Text("注：agy 与 codex 均已接入原生沙盒参数；opencode 运行在当前任务目录。")
                .font(.system(size: 10))
                .foregroundColor(GlassTheme.textTertiary)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
        }
        .padding(8)
        .frame(width: 316)
    }

    // MARK: - Actions

    private func submitInput() {
        let text = trimmedInput
        guard !text.isEmpty else { return }
        inputText = ""
        mentionDismissedAtText = nil
        mentionSelectedIndex = 0
        store.sendUserMessage(text)
    }

    private func insertMention(_ agent: AgentConfig) {
        if let atIdx = inputText.lastIndex(of: "@") {
            inputText = String(inputText[..<atIdx]) + "@\(agent.handle) "
        } else {
            inputText += "@\(agent.handle) "
        }
        mentionSelectedIndex = 0
        mentionDismissedAtText = nil
    }

    private func pickFilesToAttach() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "共享给群内 AI"
        if panel.runModal() == .OK {
            store.attachFiles(panel.urls)
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        var collected: [URL] = []
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    collected.append(url)
                } else if let url = item as? URL {
                    collected.append(url)
                }
            }
        }
        group.notify(queue: .main) {
            if !collected.isEmpty {
                store.attachFiles(collected)
            }
        }
        return true
    }

    private func shortDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "MM/dd"
        return f.string(from: date)
    }
}

// MARK: - Authentic Anti-Aliased iMessage Cutout Avatar Stack (Zero Ugly Black Rings!)

private struct IMessageCutoutAvatarStack: View {
    let members: [AgentConfig]
    let busyIds: Set<String>

    private let avatarSize: CGFloat = 22
    private let step: CGFloat = 15.5
    private let cutoutGap: CGFloat = 3.2

    var body: some View {
        let shown = Array(members.prefix(4))
        let overflow = max(0, members.count - 4)
        let totalSlots = shown.count + (overflow > 0 ? 1 : 0)
        let totalWidth = totalSlots > 0 ? avatarSize + CGFloat(totalSlots - 1) * step : avatarSize

        ZStack(alignment: .leading) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { idx, member in
                let xOff = CGFloat(idx) * step
                // True destinationOut crescent cutout: cleanly slices previous avatar so Liquid Glass shines through!
                if idx > 0 {
                    Circle()
                        .fill(Color.black)
                        .frame(width: avatarSize + cutoutGap, height: avatarSize + cutoutGap)
                        .offset(x: xOff - cutoutGap * 0.5)
                        .blendMode(.destinationOut)
                }

                IMessageAvatarCircle(
                    agent: member,
                    isBusy: busyIds.contains(member.id),
                    isOrchestrator: false,
                    ringColor: .clear,
                    size: avatarSize
                )
                .offset(x: xOff)
            }

            if overflow > 0 {
                let xOff = CGFloat(shown.count) * step
                Circle()
                    .fill(Color.black)
                    .frame(width: avatarSize + cutoutGap, height: avatarSize + cutoutGap)
                    .offset(x: xOff - cutoutGap * 0.5)
                    .blendMode(.destinationOut)

                ZStack {
                    Circle()
                        .fill(Color.gray.opacity(0.42))
                        .frame(width: avatarSize, height: avatarSize)
                    Text("+\(overflow)")
                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        .foregroundColor(.white)
                }
                .offset(x: xOff)
            }
        }
        .frame(width: totalWidth, height: avatarSize, alignment: .leading)
        .compositingGroup()
    }
}

// MARK: - Authentic macOS iMessage Style Avatar Circle

private struct IMessageAvatarCircle: View {
    let agent: AgentConfig
    let isBusy: Bool
    let isOrchestrator: Bool
    let ringColor: Color
    var size: CGFloat = 24

    var body: some View {
        ModelBrandAvatarView(
            agent: agent,
            fallbackName: agent.name,
            size: size,
            isBusy: isBusy
        )
    }
}

// MARK: - Orchestrator Popover Row

private struct OrchestratorPickerRow: View {
    let agent: AgentConfig
    let modelLabel: String
    let isSelected: Bool
    let isBusy: Bool
    let onSelect: () -> Void
    let onEdit: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onSelect) {
                HStack(spacing: 9) {
                    ModelBrandAvatarView(agent: agent, fallbackName: agent.name, size: 22, isBusy: isBusy)

                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 5) {
                            Text(agent.name)
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                .foregroundColor(GlassTheme.textPrimary)
                            Text("@\(agent.handle)")
                                .font(.system(size: 10.5))
                                .foregroundColor(GlassTheme.textTertiary)
                        }
                        Text("\(modelLabel) · \(agent.roleSummary)")
                            .font(.system(size: 10.5))
                            .foregroundColor(GlassTheme.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)

                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(GlassTheme.appleBlue)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovered {
                Button(action: onEdit) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textTertiary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("编辑 \(agent.name)")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(
                    isSelected
                        ? GlassTheme.sidebarRowSelectedFill(scheme)
                        : (isHovered ? GlassTheme.sidebarRowHoverFill(scheme) : Color.clear)
                )
        )
        .onHover { isHovered = $0 }
    }
}

// MARK: - Codex-Style Implicit Top-Right Floating Liquid Glass Todo Card

private struct FloatingTodoOverlayView: View {
    let roomId: UUID
    let todos: [TaskTodoItem]
    @ObservedObject var store: OrchestratorStore
    @Binding var isExpanded: Bool

    @Environment(\.colorScheme) private var scheme

    private var doneCount: Int {
        todos.filter { $0.status == .done }.count
    }

    private var progress: Double {
        guard !todos.isEmpty else { return 0 }
        return Double(doneCount) / Double(todos.count)
    }

    private var allDone: Bool {
        !todos.isEmpty && doneCount == todos.count
    }

    private var activeItem: TaskTodoItem? {
        todos.first(where: { $0.status == .inProgress })
            ?? todos.first(where: { $0.status == .pending })
            ?? todos.last
    }

    var body: some View {
        if isExpanded {
            expandedCard
        } else {
            collapsedPill
        }
    }

    private var collapsedPill: some View {
        Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isExpanded = true
            }
        } label: {
            HStack(spacing: 7) {
                // Mini progress ring
                ZStack {
                    Circle()
                        .stroke(GlassTheme.subtlePillFill(scheme), lineWidth: 2.2)
                    Circle()
                        .trim(from: 0, to: CGFloat(progress))
                        .stroke(
                            allDone ? GlassTheme.appleGreen : GlassTheme.appleBlue,
                            style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                    if allDone {
                        Image(systemName: "checkmark")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundColor(GlassTheme.appleGreen)
                    }
                }
                .frame(width: 15, height: 15)

                Text("\(doneCount)/\(todos.count)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundColor(allDone ? GlassTheme.appleGreen : GlassTheme.textPrimary)

                if let active = activeItem, !allDone {
                    Text(active.title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)
                        .lineLimit(1)
                        .frame(maxWidth: 156, alignment: .leading)

                    if let handle = active.assigneeHandle, !handle.isEmpty {
                        Text("@\(handle)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(GlassTheme.appleBlue)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(GlassTheme.appleBlue.opacity(0.12)))
                    }
                } else if allDone {
                    Text("任务全部完成")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(GlassTheme.appleGreen)
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundColor(GlassTheme.textTertiary)
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .liquidGlassCapsule(interactive: true)
        }
        .buttonStyle(.plain)
        .help("点击展开任务进度板（同步自 notes/TODO.md）")
    }

    private var expandedCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header
            HStack(spacing: 7) {
                Image(systemName: allDone ? "checkmark.circle.fill" : "checklist")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(allDone ? GlassTheme.appleGreen : GlassTheme.appleBlue)

                Text("任务进度")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)

                Text("\(doneCount) / \(todos.count)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundColor(allDone ? GlassTheme.appleGreen : GlassTheme.textSecondary)

                Spacer()

                Button {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                        isExpanded = false
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text("收起")
                            .font(.system(size: 10.5, weight: .medium))
                        Image(systemName: "chevron.up")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundColor(GlassTheme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
                }
                .buttonStyle(.plain)
                .help("收起为右上角小胶囊（不会清除进度）")

                Menu {
                    Button(role: .destructive) {
                        withAnimation(.easeOut(duration: 0.18)) {
                            isExpanded = false
                            store.dismissRoomTodos(in: roomId)
                        }
                    } label: {
                        Label("清空任务进度板", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textTertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("更多进度板操作")
            }

            // Sleek progress bar
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(GlassTheme.subtlePillFill(scheme))
                    Capsule()
                        .fill(allDone ? GlassTheme.appleGreen : GlassTheme.appleBlue)
                        .frame(width: max(progress > 0 ? 6 : 0, geo.size.width * CGFloat(progress)))
                        .animation(.easeOut(duration: 0.25), value: progress)
                }
            }
            .frame(height: 4)

            // Steps list
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 4) {
                    ForEach(todos) { item in
                        FloatingTodoRow(
                            item: item,
                            assignedAgent: item.assigneeHandle.flatMap { store.findAgent(byHandle: $0) },
                            isRoomBusy: store.anyAgentBusyInCurrentRoom,
                            onToggle: {
                                store.toggleTodoItemStatus(item.id, in: roomId)
                            },
                            onDispatch: {
                                store.dispatchTodoItem(item, in: roomId)
                            }
                        )
                    }
                }
            }
            .frame(maxHeight: 230)
        }
        .padding(12)
        .frame(width: 304)
        .liquidGlassCard(cornerRadius: 16, interactive: false)
    }
}

private struct FloatingTodoRow: View {
    let item: TaskTodoItem
    let assignedAgent: AgentConfig?
    let isRoomBusy: Bool
    let onToggle: () -> Void
    let onDispatch: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Button(action: onToggle) {
                Group {
                    switch item.status {
                    case .done:
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13.5))
                            .foregroundColor(GlassTheme.appleGreen)
                    case .inProgress:
                        AppleStatusDot(color: GlassTheme.appleBlue, isActive: true, size: 7)
                    case .pending:
                        Image(systemName: "circle")
                            .font(.system(size: 13))
                            .foregroundColor(GlassTheme.textTertiary)
                    }
                }
                .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .help(item.status == .done ? "标记为未完成" : "标记为已完成")

            Text(item.title)
                .font(.system(size: 11.5, weight: item.status == .inProgress ? .semibold : .regular))
                .foregroundColor(item.status == .done ? GlassTheme.textTertiary : GlassTheme.textPrimary)
                .strikethrough(item.status == .done, color: GlassTheme.textTertiary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            if isHovered && item.status != .done && !isRoomBusy {
                Button(action: onDispatch) {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8))
                        Text("执行")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
                }
                .buttonStyle(.plain)
                .help(item.assigneeHandle.map { "立即派给 @\($0) 执行这一步" } ?? "立即派给当前总控执行这一步")
                .transition(.opacity)
            } else if let handle = item.assigneeHandle, !handle.isEmpty {
                HStack(spacing: 3.5) {
                    if let ag = assignedAgent {
                        ModelBrandAvatarView(agent: ag, fallbackName: ag.name, size: 13, isBusy: false)
                    }
                    Text("@\(handle)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(item.status == .done ? GlassTheme.textTertiary : GlassTheme.textSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2)
                .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(
                    item.status == .inProgress
                        ? GlassTheme.appleBlue.opacity(scheme == .dark ? 0.12 : 0.08)
                        : (isHovered ? GlassTheme.sidebarRowHoverFill(scheme) : Color.clear)
                )
        )
        .onHover { isHovered = $0 }
    }
}

// MARK: - Refined Adaptive Sidebar Row

private struct SidebarRoomRow: View {
    let room: TaskRoom
    let isSelected: Bool
    let isRunning: Bool
    let hasWatchdog: Bool
    let timeLabel: String
    let onSelect: () -> Void
    let onOpenFolder: () -> Void
    let onDelete: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                if hasWatchdog {
                    Circle()
                        .fill(GlassTheme.appleOrange)
                        .frame(width: 5.5, height: 5.5)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(room.title)
                        .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                        .foregroundColor(isSelected ? GlassTheme.textPrimary : GlassTheme.textSecondary)
                        .lineLimit(1)

                    Text(timeLabel)
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundColor(GlassTheme.textTertiary)
                }

                Spacer(minLength: 4)

                if isRunning {
                    SidebarRunningSpinner()
                        .help("该任务群正在运行中")
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        isSelected
                            ? GlassTheme.sidebarRowSelectedFill(scheme)
                            : (isHovered ? GlassTheme.sidebarRowHoverFill(scheme) : Color.clear)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("在访达中打开文件夹") {
                onOpenFolder()
            }
            Divider()
            Button("删除任务群", role: .destructive) {
                onDelete()
            }
        }
    }
}

private struct SidebarRunningSpinner: View {
    @State private var angle: Double = 0

    var body: some View {
        ZStack {
            Circle()
                .stroke(GlassTheme.textTertiary.opacity(0.28), lineWidth: 1.6)
            Circle()
                .trim(from: 0, to: 0.34)
                .stroke(
                    GlassTheme.appleBlue,
                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
                )
                .rotationEffect(.degrees(angle))
        }
        .frame(width: 12, height: 12)
        .onAppear {
            angle = 0
            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                angle = 360
            }
        }
        .onDisappear {
            angle = 0
        }
    }
}
