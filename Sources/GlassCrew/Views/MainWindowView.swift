import SwiftUI
import GlassCrewCore
import Synchronization
import UniformTypeIdentifiers

extension Notification.Name {
    static let glassCrewOpenWatchdogSheet = Notification.Name("glassCrewOpenWatchdogSheet")
    static let glassCrewOpenSettingsSheet = Notification.Name("glassCrewOpenSettingsSheet")
    static let glassCrewOpenAddAgentSheet = Notification.Name("glassCrewOpenAddAgentSheet")
    static let glassCrewToggleGalaxyView = Notification.Name("glassCrewToggleGalaxyView")
    static let glassCrewToggleUsageView = Notification.Name("glassCrewToggleUsageView")
    static let glassCrewToggleOverviewInspector = Notification.Name("glassCrewToggleOverviewInspector")
    static let glassCrewOpenCheckpointPreview = Notification.Name("glassCrewOpenCheckpointPreview")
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
    @State private var showUndoCheckpointPopover = false
    @State private var showGalaxyView = false
    @State private var showUsageView = false
    @State private var showOverviewInspector = false
    @State private var isTodoCardExpanded = false
    @State private var topChromeHeight: CGFloat = 68
    @State private var detailWidth: CGFloat = 900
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

    var body: some View {
        ZStack {
            // Authentic Apple macOS layout:
            // Left: native translucent .sidebar vibrancy | Right: clean solid adaptive Light/Dark canvas
            // Floating controls ONLY use Liquid Glass on top of the solid canvas!
            HStack(spacing: 0) {
                if sidebarVisible {
                    RoomSidebarView(
                        store: store,
                        showGalaxyView: $showGalaxyView,
                        showUsageView: $showUsageView,
                        showNewTaskCrewPopover: $showNewTaskCrewPopover,
                        customNewTaskIds: $customNewTaskIds,
                        showFreeNewTaskMembers: $showFreeNewTaskMembers,
                        onOpenSettings: { showSettingsSheet = true }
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
        .onAppear {
            appearanceMode.applyToApplication()
        }
        .onChange(of: appearanceRaw) { _, _ in
            appearanceMode.applyToApplication()
        }
        .onChange(of: store.selectedRoomId) { _, _ in
            isTodoCardExpanded = false
            showUndoCheckpointPopover = false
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
        .onReceive(NotificationCenter.default.publisher(for: .glassCrewOpenCheckpointPreview)) { _ in
            store.refreshCanUndoForCurrentRoom()
            showUndoCheckpointPopover = true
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
        .onReceive(NotificationCenter.default.publisher(for: .glassCrewToggleOverviewInspector)) { _ in
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                showGalaxyView = false
                showUsageView = false
                showOverviewInspector.toggle()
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
                ChatTimelineView(
                    store: store,
                    followsLatest: $followsLatest,
                    savedChatAnchors: $savedChatAnchors,
                    visibleChatAnchor: $visibleChatAnchor,
                    historyLimits: $historyLimits,
                    detailWidth: detailWidth
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            detailWidth = max(480, newWidth)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 6) {
                RoomHeaderView(
                    store: store,
                    sidebarVisible: $sidebarVisible,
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
            MessageComposerView(
                store: store,
                inputText: $inputText,
                mentionSelectedIndex: $mentionSelectedIndex,
                mentionDismissedAtText: $mentionDismissedAtText,
                showPermissionPopover: $showPermissionPopover,
                activeOrchestratorName: activeOrchestratorName
            )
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

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let roomId = store.currentRoom?.id, !providers.isEmpty else { return false }
        let collected = Mutex<[URL?]>(Array(repeating: nil, count: providers.count))
        let group = DispatchGroup()
        for (index, provider) in providers.enumerated() {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                collected.withLock { $0[index] = url }
            }
        }
        group.notify(queue: .main) {
            let urls = collected.withLock { $0.compactMap { $0 } }
            store.attachFiles(urls, roomId: roomId)
        }
        return true
    }
}
