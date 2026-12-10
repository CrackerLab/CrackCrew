import AppKit
import SwiftUI
import GlassCrewCore

struct RoomSidebarView: View {
    @ObservedObject var store: OrchestratorStore
    @Binding var showGalaxyView: Bool
    @Binding var showUsageView: Bool
    @Binding var showNewTaskCrewPopover: Bool
    @Binding var customNewTaskIds: Set<String>
    @Binding var showFreeNewTaskMembers: Bool
    let onOpenSettings: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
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
                        CrackerMiniGlyph()
                            .frame(width: 14, height: 14)
                        Text("新任务")
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                    }
                    .foregroundColor(GlassTheme.textPrimary)
                    .padding(.leading, 11)
                    .padding(.trailing, 6)
                    .frame(height: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("使用默认班底立即新建任务群")

                Rectangle()
                    .fill(GlassTheme.hairline(scheme))
                    .frame(width: 0.5, height: 16)

                Button {
                    customNewTaskIds = []
                    showFreeNewTaskMembers = false
                    showNewTaskCrewPopover.toggle()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textSecondary)
                        .frame(width: 28, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("选择群成员组合新建任务")
                .popover(isPresented: $showNewTaskCrewPopover, arrowEdge: .bottom) {
                    NewTaskCrewPopover(
                        store: store,
                        customNewTaskIds: $customNewTaskIds,
                        showFreeNewTaskMembers: $showFreeNewTaskMembers,
                        onCreate: { ids in
                            showNewTaskCrewPopover = false
                            showGalaxyView = false
                            showUsageView = false
                            _ = store.createNewRoom(title: "新任务", seedWelcome: false, customMemberIds: ids)
                        }
                    )
                }
            }
            .frame(height: 34)
            .liquidGlassCard(cornerRadius: 10, interactive: false)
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
                    onOpenSettings()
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
        .allowsWindowActivationEvents()
        .background(AdaptiveSidebarBackdrop(material: .sidebar).ignoresSafeArea())
        .overlay(
            Rectangle()
                .fill(GlassTheme.hairline(scheme))
                .frame(width: 0.5),
            alignment: .trailing
        )
    }

    private func shortDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "MM/dd"
        return f.string(from: date)
    }
}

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
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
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
            .padding(.leading, isSelected ? 12 : 10)
            .padding(.trailing, 10)
            .padding(.vertical, 7.5)
            .background(
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            isSelected
                                ? (scheme == .dark ? Color(white: 1.0, opacity: 0.12) : Color(white: 1.0, opacity: 0.88))
                                : (isHovered ? GlassTheme.sidebarRowHoverFill(scheme) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(
                                    isSelected ? GlassTheme.appleBlue.opacity(scheme == .dark ? 0.30 : 0.20) : Color.clear,
                                    lineWidth: 0.75
                                )
                        )
                        .shadow(
                            color: isSelected && scheme == .light ? Color(red: 0.04, green: 0.24, blue: 0.62, opacity: 0.07) : .clear,
                            radius: 5, x: 0, y: 1.5
                        )

                    if isSelected {
                        Capsule()
                            .fill(GlassTheme.appleBlue)
                            .frame(width: 3, height: 22)
                            .padding(.leading, 3.5)
                            .transition(.opacity.combined(with: .scale(scale: 0.7)))
                    }
                }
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

private struct CrackerMiniGlyph: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3.8, style: .continuous)
                .stroke(GlassTheme.textPrimary.opacity(0.86), lineWidth: 1.35)
                .padding(1)
            HStack(spacing: 2.6) {
                Capsule()
                    .fill(GlassTheme.textPrimary.opacity(0.88))
                    .frame(width: 1.7, height: 4.2)
                Capsule()
                    .fill(GlassTheme.textPrimary.opacity(0.88))
                    .frame(width: 1.7, height: 4.2)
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
