import SwiftUI
import GlassCrewCore
import UniformTypeIdentifiers

struct MainWindowView: View {
    static let minimumContentSize = CGSize(width: 880, height: 600)
    @ObservedObject var store: OrchestratorStore
    var draftReview: WindowDraftReview = .shared
    @AppStorage("glasscrew.appearance") private var appearanceRaw: String = AppAppearanceMode.system.rawValue
    @Environment(\.colorScheme) private var scheme

    @State private var sidebarVisible = true
    @State private var narrowCanvas = false
    @State private var compactHeader = false
    // The window owns the lifetime, only its editor observes a room's fields.
    @State private var drafts = ComposerDrafts()
    @State private var scrollMemory = ChatScrollMemory()
    @State private var historyLimits: [UUID: Int] = [:]
    @State private var isDropTargeted = false

    @State private var showOrchestratorPicker = false
    @State private var showGroupMembersPopover = false
    @State private var showNewTaskCrewPopover = false
    @State private var customNewTaskIds: Set<String> = []
    @State private var showFreeInvitableMembers = false
    @State private var showFreeNewTaskMembers = false
    @State private var showPermissionPopover = false
    @State private var showUndoCheckpointPopover = false
    @State private var showGalaxyView = false
    @State private var showUsageView = false
    @State private var showOverviewInspector = false
    @State private var isTodoCardExpanded = false
    @State private var topChromeHeight: CGFloat = 68

    @State private var showAddAgentSheet = false
    @State private var editingAgent: AgentConfig?
    @State private var showWatchdogSheet = false
    @State private var showSettingsSheet = false
    @State private var switchingRooms = false
    @State private var rename: RoomRenameRequest?
    @State private var focusRequest: ComposerFocus?

    private struct ComposerFocus {
        let id = UUID()
        let room: UUID
    }

    private var appearanceMode: AppAppearanceMode {
        AppAppearanceMode(rawValue: appearanceRaw) ?? .system
    }

    private var activeOrchestratorName: String {
        store.activeOrchestrator?.name ?? "总控"
    }

    // Reserve room for a usable composer when the inspector is open. Keep
    // the user's preference so closing the inspector restores the sidebar.
    private var sidebarIsShown: Bool {
        sidebarVisible && !(narrowCanvas && showOverviewInspector && !showGalaxyView && !showUsageView)
    }

    private var sidebarBinding: Binding<Bool> {
        Binding(get: { sidebarIsShown }, set: { visible in
            if visible && narrowCanvas { showOverviewInspector = false }
            sidebarVisible = visible
        })
    }

    var body: some View {
        ZStack {
            // Authentic Apple macOS layout:
            // Left: native translucent .sidebar vibrancy | Right: clean solid adaptive Light/Dark canvas
            // Floating controls ONLY use Liquid Glass on top of the solid canvas!
            HStack(spacing: 0) {
                if sidebarIsShown {
                    RoomSidebarView(
                        store: store,
                        drafts: drafts,
                        decisionDrafts: scrollMemory.decisionDrafts,
                        draftReview: draftReview,
                        showGalaxyView: $showGalaxyView,
                        showUsageView: $showUsageView,
                        showNewTaskCrewPopover: $showNewTaskCrewPopover,
                        customNewTaskIds: $customNewTaskIds,
                        showFreeNewTaskMembers: $showFreeNewTaskMembers,
                        onOpenSettings: { showSettingsSheet = true },
                        onSwitchRoom: { switchingRooms = true },
                        onRename: { rename = RoomRenameRequest($0) }
                    )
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
                    HStack(spacing: 0) {
                        detailCanvas
                            // A multiline recovery notice must reflow inside the current
                            // window, not raise its minimum size when switching tasks.
                            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                            .background(GlassTheme.detailCanvasBackground(scheme).ignoresSafeArea())

                        if showOverviewInspector, let room = store.currentRoom {
                            RoomOverviewInspectorView(
                                store: store,
                                room: room,
                                onClose: {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                        showOverviewInspector = false
                                    }
                                },
                                onJumpToRoom: { roomId in
                                    store.selectRoom(roomId)
                                },
                                onShowCheckpoint: {
                                    store.refreshCanUndoForCurrentRoom()
                                    showUndoCheckpointPopover = true
                                }
                            )
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                        }
                    }
                    .transition(.opacity)
                }
            }
            .ignoresSafeArea(.container, edges: .top)

            // Drag & Drop Liquid Glass Overlay
            if isDropTargeted, !showUsageView, !showGalaxyView, let room = store.currentRoom {
                ZStack {
                    Color(white: scheme == .dark ? 0.0 : 1.0, opacity: 0.35)
                    VStack(spacing: 10) {
                        Image(systemName: "doc.badge.plus")
                            .font(.system(size: 32, weight: .light))
                            .foregroundColor(GlassTheme.textPrimary)
                        Text(verbatim: "松开以添加到「\(room.title)」")
                            .lineLimit(2)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(GlassTheme.textPrimary)
                        Text("只接受普通文件。导入后本任务成员均可读取。")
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

            if (showUsageView || showGalaxyView), let toast = store.toastMessage {
                VStack {
                    Spacer()
                    TaskNotice(text: toast).padding(.bottom, 26)
                }
                .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.18), value: isDropTargeted)
        .animation(.easeInOut(duration: 0.2), value: store.toastMessage)
        .onGeometryChange(for: Bool.self) { $0.size.height < 680 } action: { short in
            if compactHeader != short { compactHeader = short }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 1_100 } action: { isNarrow in
            if narrowCanvas != isNarrow { narrowCanvas = isNarrow }
        }
        .background {
            WindowDraftAnchor(review: draftReview) { [weak drafts, weak memory = scrollMemory, weak store] in
                guard let store, let drafts, let memory else { return [] }
                let rooms = store.rooms
                return drafts.unsentRooms.intersection(rooms.map(\.id)).union(memory.decisionDrafts.unsentRooms(in: rooms))
            }
            .frame(width: 0, height: 0)
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard !showGalaxyView, !showUsageView, let roomID = store.currentRoom?.id else { return false }
            return AttachmentDrop.start(providers, roomID: roomID, store: store)
        }
        .onAppear {
            appearanceMode.applyToApplication()
        }
        .onChange(of: appearanceRaw) { _, _ in
            appearanceMode.applyToApplication()
        }
        .onChange(of: store.selectedRoomId) { oldID, _ in
            // Removing the last task creates a replacement in the same run loop.
            // Its count is unchanged, so the count observer alone misses it.
            if let oldID, !store.rooms.contains(where: { $0.id == oldID }) {
                let ids = Set(store.rooms.map(\.id))
                drafts.keep(ids)
                scrollMemory.decisionDrafts.keepRooms(ids)
            }
            isTodoCardExpanded = false
            showUndoCheckpointPopover = false
            showPermissionPopover = false
        }
        .onChange(of: store.rooms.count) { _, _ in
            let ids = Set(store.rooms.map(\.id))
            drafts.keep(ids)
            scrollMemory.decisionDrafts.keepRooms(ids)
        }
        .focusedSceneValue(\.workspaceMenu, WorkspaceMenuActions(perform: perform))
        .task(id: focusRequest?.id) {
            guard let request = focusRequest else { return }
            // Allow the outgoing sheet to detach and the room editor to mount.
            for _ in 0..<24 {
                guard !Task.isCancelled, request.room == store.selectedRoomId else { return }
                if let editor = drafts.draft(for: request.room).coordinator?.editor,
                   let window = editor.window, window.isKeyWindow, window.attachedSheet == nil {
                    guard !editor.hasMarkedText() else { return }
                    window.makeFirstResponder(editor)
                    return
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        .sheet(isPresented: $switchingRooms) {
            RoomSwitcher(store: store, drafts: drafts, decisions: scrollMemory.decisionDrafts, select: openRoom)
        }
        .sheet(item: $rename) { request in
            RoomRenameSheet(store: store, request: request)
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

    private func openRoom(_ id: UUID) {
        guard store.rooms.contains(where: { $0.id == id }) else {
            store.showToast("该任务已删除。")
            return
        }
        showGalaxyView = false
        showUsageView = false
        store.selectRoom(id)
        focusRequest = ComposerFocus(room: id)
    }

    private func perform(_ command: WorkspaceCommand) {
        guard !store.isLoadingData else { return }
        switch command {
        case .create:
            guard store.canModifyData else { return }
            openRoom(store.createNewRoom().id)
        case .switchRoom: switchingRooms = true
        case .rename: rename = store.currentRoom.map(RoomRenameRequest.init)
        case .watchdog: showWatchdogSheet = true
        case .settings: showSettingsSheet = true
        case .add: showAddAgentSheet = true
        case .undo:
            showGalaxyView = false
            showUsageView = false
            store.refreshCanUndoForCurrentRoom()
            showUndoCheckpointPopover = true
        case .galaxy:
            withAnimation(.easeOut(duration: 0.22)) {
                showUsageView = false
                showGalaxyView.toggle()
            }
        case .usage:
            withAnimation(.easeOut(duration: 0.22)) {
                showGalaxyView = false
                showUsageView.toggle()
            }
        case .inspector:
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                let fromDashboard = showGalaxyView || showUsageView
                showGalaxyView = false
                showUsageView = false
                showOverviewInspector = fromDashboard || !showOverviewInspector
            }
        }
    }

    private var detailCanvas: some View {
        Group {
            if let room = store.currentRoom {
                if room.messages.isEmpty {
                    emptyCanvasView(for: room)
                } else {
                    ChatTimelineView(
                        store: store,
                        roomId: room.id,
                        scrollMemory: scrollMemory,
                        historyLimits: $historyLimits
                    )
                    .environment(\.recoveryDraft, drafts.draft(for: room.id))
                    .id(room.id)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 6) {
                RoomHeaderView(
                    store: store,
                    compact: compactHeader,
                    sidebarVisible: sidebarBinding,
                    showOrchestratorPicker: $showOrchestratorPicker,
                    showGroupMembersPopover: $showGroupMembersPopover,
                    showFreeInvitableMembers: $showFreeInvitableMembers,
                    showUndoCheckpointPopover: $showUndoCheckpointPopover,
                    showOverviewInspector: $showOverviewInspector,
                    activeOrchestratorName: activeOrchestratorName,
                    onAddAgent: { showAddAgentSheet = true },
                    onEditAgent: { editingAgent = $0 }
                )
                .padding(.horizontal, 18)
                .padding(.top, 11)
                .padding(.bottom, 4)

                if !sidebarIsShown, let room = store.currentRoom {
                    Button { switchingRooms = true } label: {
                        HStack(spacing: 5) {
                            Text(verbatim: room.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                            Image(systemName: "chevron.down").font(.system(size: 9, weight: .medium))
                        }
                        .foregroundStyle(GlassTheme.textSecondary)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("切换任务（⌘K）")
                    .contextMenu {
                        Button("重命名任务…") { rename = RoomRenameRequest(room) }
                    }
                }
                // Implicit Dynamic Island Review Pill & Watchdog HUD (0px height when idle)
                WatchdogBannerView(store: store)
            }
            .frame(maxWidth: .infinity)
            .background { ConversationEdge(isHeader: true) }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height.rounded()
            } action: { newHeight in
                let clamped = max(47, newHeight)
                if abs(clamped - topChromeHeight) >= 1 {
                    topChromeHeight = clamped
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let id = store.currentRoom?.id {
                VStack(alignment: .leading, spacing: 6) {
                    if let blocked = store.blockedCodexMember {
                        CodexStatusView(store: store, agent: blocked, composer: true)
                            .padding(10)
                            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                            .frame(maxWidth: 920)
                            .frame(maxWidth: .infinity)
                    }
                    ConversationActions(store: store, roomID: id, draft: drafts.draft(for: id),
                                        decisions: scrollMemory.decisionDrafts)
                        .id(id)
                    MessageComposerView(
                        store: store, roomID: id, draft: drafts.draft(for: id),
                        showPermissionPopover: $showPermissionPopover,
                        activeOrchestratorName: activeOrchestratorName
                    )
                    .id(id)
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity)
                .background { ConversationEdge(isHeader: false) }
                .overlay(alignment: .top) {
                    if let toast = store.toastMessage {
                        TaskNotice(text: toast)
                            .padding(.horizontal, 16)
                            .visualEffect { notice, proxy in
                                notice.offset(y: -proxy.size.height - 6)
                            }
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            let hasTodos = store.currentRoom?.todos?.isEmpty == false
            Group {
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
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: hasTodos)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: topChromeHeight)
        }
    }

    private func emptyCanvasView(for room: TaskRoom) -> some View {
        VStack(spacing: 14) {
            Spacer()

            AppleTriadEmblem()
                .padding(.bottom, 2)

            Text(room.title == "新任务" || room.title == "欢迎工作台" ? "开始新任务" : room.title)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(GlassTheme.textPrimary)

            Text(store.currentRoomMembers.isEmpty
                 ? "请先添加或启用一位成员，再开始协作。"
                 : "直接输入会发给「\(activeOrchestratorName)」，也可以用 @ 指定成员。")
                .font(.system(size: 12.5))
                .foregroundColor(GlassTheme.detailText(scheme))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

}

private struct TaskNotice: View {
    let text: String
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color(white: scheme == .dark ? 0.09 : 0.99))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 8)
            .padding(.horizontal, 15)
            .background(Color(white: scheme == .dark ? 0.95 : 0.16), in: RoundedRectangle(cornerRadius: 15))
            .shadow(color: .black.opacity(0.12), radius: 5, y: 1)
            .frame(maxWidth: 540)
    }
}

/// Follow the real header and composer bounds, including status notices,
/// card recovery controls, multi-line text and review banners.
private struct ConversationEdge: View {
    let isHeader: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let fill = GlassTheme.detailCanvasBackground(scheme)
        fill.overlay(alignment: isHeader ? .bottom : .top) {
            LinearGradient(colors: [fill, fill.opacity(0)],
                           startPoint: isHeader ? .top : .bottom,
                           endPoint: isHeader ? .bottom : .top)
                .frame(height: 12)
                .offset(y: isHeader ? 12 : -12)
        }
        .allowsHitTesting(false)
    }
}
