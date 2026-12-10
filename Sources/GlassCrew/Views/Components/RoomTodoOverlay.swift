import SwiftUI
import GlassCrewCore

struct FloatingTodoOverlayView: View {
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
