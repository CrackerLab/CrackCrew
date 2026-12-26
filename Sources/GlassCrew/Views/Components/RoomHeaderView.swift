import SwiftUI
import GlassCrewCore

struct RoomHeaderView: View {
    @ObservedObject var store: OrchestratorStore
    let compact: Bool
    @Binding var sidebarVisible: Bool
    @Binding var showOrchestratorPicker: Bool
    @Binding var showGroupMembersPopover: Bool
    @Binding var showFreeInvitableMembers: Bool
    @Binding var showUndoCheckpointPopover: Bool
    @Binding var showOverviewInspector: Bool
    let activeOrchestratorName: String
    let onAddAgent: () -> Void
    let onEditAgent: (AgentConfig) -> Void
    @State private var searchRoom: TaskRoom?
    @State private var preparingPreview = false
    @Environment(\.colorScheme) private var scheme

    // Dynamic vibrancy can invert a system label on glass. Resolve the
    // foreground against the actual canvas, as for the composer controls.
    private var controlInk: Color { Color(white: scheme == .dark ? 0.87 : 0.24) }
    private var secondaryInk: Color { Color(white: scheme == .dark ? 0.71 : 0.37) }

    var body: some View {
        let currentOrch = store.activeOrchestrator
        let orchBusy = currentOrch.map { store.runtimeStates[$0.id]?.isBusy == true } ?? false
        let roomCrew = store.currentRoomMembers
        let satellites = roomCrew.filter { $0.id != currentOrch?.id }
        let busyIds = Set(roomCrew.filter { store.runtimeStates[$0.id]?.isBusy == true }.map(\.id))

        let clusterLayout = compact ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 3))

        return HStack(spacing: 8) {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        sidebarVisible.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(GlassTheme.textPrimary)
                        .frame(width: 32, height: 32)
                        .background {
                            Capsule()
                                .fill(GlassTheme.subtlePillFill(scheme))
                                .allowsHitTesting(false)
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(sidebarVisible ? "收起任务栏" : "展开任务栏")
                .frame(width: 126, alignment: sidebarVisible ? .leading : .trailing)

                windowDragArea

                clusterLayout {
                    IMessageGroupHeaderCluster(
                        orchestrator: currentOrch,
                        orchestratorName: activeOrchestratorName,
                        orchestratorBusy: orchBusy,
                        satellites: satellites,
                        busyIds: busyIds,
                        onTapOrchestrator: { showOrchestratorPicker.toggle() },
                        onTapMembers: { showGroupMembersPopover.toggle() }
                    )
                    .scaleEffect(compact ? 0.72 : 1)
                    .frame(width: compact ? 54 : nil, height: compact ? 32 : nil)
                    .popover(isPresented: $showOrchestratorPicker, arrowEdge: .bottom) {
                        orchestratorDropdownList
                    }

                    // Compact iMessage-style dual caption pill right beneath the cluster
                    HStack(spacing: 5) {
                        Button {
                            showOrchestratorPicker.toggle()
                        } label: {
                            HStack(spacing: 3) {
                                Text(activeOrchestratorName)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(controlInk)
                                    .lineLimit(1)
                                    .frame(maxWidth: compact ? 90 : 140, alignment: .leading)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(secondaryInk)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(currentOrch.map { "当前总控：\($0.name) · \(store.effectiveModelDisplay(for: $0).shortLabel)（点击切换总控）" } ?? "点击切换总控")

                        Text("·")
                            .font(.system(size: 11))
                            .foregroundStyle(secondaryInk)

                        Button {
                            showGroupMembersPopover.toggle()
                        } label: {
                            HStack(spacing: 3) {
                                Text("\(roomCrew.count) 位成员")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(controlInk)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(secondaryInk)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("管理本群成员、切换型号或邀请新同事")
                        .popover(isPresented: $showGroupMembersPopover, arrowEdge: .bottom) {
                            GroupMembersPopover(
                                store: store,
                                showFreeInvitableMembers: $showFreeInvitableMembers,
                                onAddAgent: {
                                    showGroupMembersPopover = false
                                    onAddAgent()
                                },
                                onEditAgent: { agent in
                                    showGroupMembersPopover = false
                                    onEditAgent(agent)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .liquidGlassCapsule(interactive: false)
                }
                .fixedSize(horizontal: true, vertical: false)

                windowDragArea

                topUtilityControls
                    .frame(width: 126, alignment: .trailing)
            }
        .allowsWindowActivationEvents()
        .focusedSceneValue(\.roomMenu, menuActions)
        .modifier(CompressionConfirmation(store: store, preparing: $preparingPreview))
        .sheet(item: $searchRoom) { room in
            RoomHistorySheet(room: room)
        }
        .onChange(of: store.selectedRoomId) { _, _ in
            searchRoom = nil
            preparingPreview = false
        }
    }

    private var menuActions: RoomMenuActions {
        RoomMenuActions(find: canFind ? openSearch : nil, preview: canPreview ? requestPreview : nil)
    }

    private var canFind: Bool {
        searchRoom == nil && store.currentRoom?.messages.isEmpty == false
    }

    private var canPreview: Bool {
        canFind && !preparingPreview && store.canModifyData && !store.anyAgentBusyInCurrentRoom
            && !store.isCompressingContext
    }

    private func openSearch() {
        if canFind { searchRoom = store.currentRoom }
    }

    private func requestPreview() {
        if canPreview { preparingPreview = true }
    }

    private var windowDragArea: some View {
        Spacer(minLength: 0)
            .frame(height: 32)
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
    }

    private var topUtilityControls: some View {
        HStack(spacing: 2) {
            if store.canUndoCurrentRoom || store.isUndoingInCurrentRoom || showUndoCheckpointPopover {
                Button {
                    store.refreshCanUndoForCurrentRoom()
                    showUndoCheckpointPopover.toggle()
                } label: {
                    Group {
                        if store.isUndoingInCurrentRoom {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.72)
                        } else {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(showUndoCheckpointPopover ? GlassTheme.appleBlue : controlInk)
                        }
                    }
                    .frame(width: 28, height: 28)
                    .background(
                        Circle().fill(showUndoCheckpointPopover ? GlassTheme.appleBlue.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(store.isUndoingInCurrentRoom)
                .help("检查点回退：查看上一轮文件改动并选择回退方式")
                .popover(isPresented: $showUndoCheckpointPopover, arrowEdge: .bottom) {
                    CheckpointUndoPopover(store: store, isPresented: $showUndoCheckpointPopover)
                }
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            }

            Button(action: openSearch) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(controlInk)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canFind)
            .accessibilityLabel("在当前群中查找")
            .help("在当前群中查找（⌘F）")

            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    showOverviewInspector.toggle()
                }
            } label: {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(showOverviewInspector ? GlassTheme.appleBlue : controlInk)
                    .frame(width: 28, height: 28)
                    .background(
                        Circle().fill(showOverviewInspector ? GlassTheme.appleBlue.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("展开或收起任务摘要面板（⌘I）")

            Button {
                store.openCurrentRoomFolder()
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(controlInk)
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

    private var orchestratorDropdownList: some View {
        let enabledAgents = store.currentRoomMembers
        let roomId = store.currentRoom?.id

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
                                if let roomId { store.selectOrchestrator(agent.id, in: roomId) }
                                showOrchestratorPicker = false
                            },
                            onEdit: {
                                showOrchestratorPicker = false
                                onEditAgent(agent)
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
                onAddAgent()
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
}

private struct OrchestratorPickerRow: View {
    let agent: AgentConfig
    let modelLabel: String
    let isSelected: Bool
    let isBusy: Bool
    let onSelect: () -> Void
    let onEdit: () -> Void

    @State private var searchRoom: TaskRoom?
    @State private var preparingPreview = false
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
