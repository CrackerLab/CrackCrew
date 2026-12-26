import SwiftUI
import GlassCrewCore
import AppKit

/// Codex / Antigravity-inspired slide-out Task Overview Inspector (⌘I).
/// 100% local, zero extra LLM calls — summarizes Goal/Todo/Brief, participating AI colleagues,
/// input sources & Galaxy RAG links, and workspace deliverable artifacts.
struct RoomOverviewInspectorView: View {
    @ObservedObject var store: OrchestratorStore
    let room: TaskRoom
    let onClose: () -> Void
    let onJumpToRoom: (UUID) -> Void
    let onShowCheckpoint: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var workspaceData: (roomID: UUID, brief: String?, files: [String])?
    @State private var relatedData: (roomID: UUID, links: [(UUID, GalaxyNodeKind)])?
    @State private var showFullBrief = false
    @State private var showAllColleagues = false
    @State private var showAllArtifacts = false
    @State private var showAllSources = false

    private var workspaceBrief: String? { workspaceData?.roomID == room.id ? workspaceData?.brief : nil }
    private var visibleFiles: [String] { workspaceData?.roomID == room.id ? workspaceData?.files ?? [] : [] }

    private struct ColleagueStat: Identifiable {
        let id: String
        let agent: AgentConfig?
        let name: String
        let modelLabel: String
        let activity: RoomMemberActivity
        let usage: RoomTokenTotals?
        let isPresent: Bool
        let isOrchestrator: Bool
        let isBusy: Bool
    }

    private struct RelatedRoomLink: Identifiable {
        let id: UUID
        let title: String
        let kindLabel: String
    }

    private var colleagueStats: [ColleagueStat] {
        let history = store.overviewHistory(in: room)
        let usage = store.overviewUsage(in: room.id)
        let activeOrchId = store.activeOrchestrator?.id
        let roster = store.members(in: room)
        let present = Set(roster.map(\.id))
        var ids = history.speakerIDs
        var seen = Set(ids)
        for agent in roster where seen.insert(agent.id).inserted { ids.append(agent.id) }

        return ids.map { aid in
            let agent = store.agents.first(where: { $0.id == aid })
            let activity = history.activity[aid] ?? RoomMemberActivity()
            let modelLabel: String
            if present.contains(aid), let agent {
                // Show the next dispatch target immediately, even if the last request failed.
                let configured = store.effectiveModelDisplay(for: agent).shortLabel
                let effort = (agent.reasoningEffort ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                modelLabel = effort.isEmpty ? configured : configured + " · " + ModelCatalogService.effortShortBadge(effort)
            } else if let model = activity.lastModel {
                modelLabel = "历史 · " + store.friendlyModelLabel(for: model, driver: agent?.driver)
            } else {
                modelLabel = "历史成员"
            }
            return ColleagueStat(
                id: aid, agent: agent, name: agent?.name ?? activity.lastSender ?? aid,
                modelLabel: modelLabel, activity: activity, usage: usage.members[aid],
                isPresent: present.contains(aid), isOrchestrator: aid == activeOrchId,
                isBusy: store.runtimeStates[aid]?.isBusy == true
            )
        }
    }

    private var attachedSources: [FileCardItem] { store.overviewHistory(in: room).sources }

    private var artifacts: [RoomArtifact] {
        store.overviewHistory(in: room).artifacts(including: visibleFiles)
    }

    private var relatedGalaxyRooms: [RelatedRoomLink] {
        guard let relatedData, relatedData.roomID == room.id else { return [] }
        return relatedData.links.compactMap { id, kind in
            guard let target = store.rooms.first(where: { $0.id == id }) else { return nil }
            return RelatedRoomLink(id: id, title: target.title, kindLabel: kind.displayName)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(GlassTheme.appleBlue)
                Text("任务摘要")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)
                Text("⌘I")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundColor(GlassTheme.textTertiary)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(GlassTheme.textSecondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(GlassTheme.subtlePillFill(scheme)))
                }
                .buttonStyle(.plain)
                .help("关闭任务摘要面板")
            }
            .padding(.horizontal, 14)
            .padding(.top, 18)
            .padding(.bottom, 10)

            Divider()

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 12) {
                    overviewSection
                    colleaguesSection
                    artifactsSection
                    recallSection
                    sourcesSection
                }
                .padding(12)
            }
            .disableNativeScrollEdgeEffect()
        }
        .frame(width: 300)
        .background(GlassTheme.detailCanvasBackground(scheme).ignoresSafeArea())
        .overlay(
            Rectangle()
                .fill(GlassTheme.hairline(scheme))
                .frame(width: 0.5),
            alignment: .leading
        )
        .task(id: "\(room.id.uuidString)-\(room.messages.count)-\(room.updatedAt.timeIntervalSince1970)") {
            await reloadWorkspaceSummary()
        }
        .task(id: "\(room.id.uuidString)-\(store.galaxySnapshot.indexedAt.timeIntervalSince1970)") {
            let links = await store.overviewRelatedRooms(to: room.id)
            guard !Task.isCancelled else { return }
            relatedData = (room.id, links)
        }
        .onChange(of: room.id) { _, _ in
            showAllColleagues = false
            showAllArtifacts = false
            showAllSources = false
            showFullBrief = false
        }
    }

    // MARK: - 1. Goal, Todo & Consensus Overview

    private var overviewSection: some View {
        let ctx = store.currentRoomContextMetrics
        let todos = room.todos ?? []
        let doneCount = todos.filter { $0.status == .done }.count

        return inspectorCard(title: "概览", icon: "sparkles") {
            VStack(alignment: .leading, spacing: 8) {
                Text(room.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)
                    .lineLimit(2)

                HStack(spacing: 5) {
                    badgePill(store.permissionMode.shortTitle + "沙盒", tint: GlassTheme.appleBlue)
                    badgePill("上下文 \(ctx.activeMessageCount) 条", tint: GlassTheme.textSecondary)
                        .help("可用的对话消息，未送达、失败、停止或已归入简报的内容不计入条数。")
                    badgePill("约 \(ctx.formattedTokens) tok", tint: GlassTheme.textSecondary)
                        .help("估算当前上下文大小，包含已有简报的预留量。")
                }
                .lineLimit(1)
                .minimumScaleFactor(0.86)

                if !todos.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("进度板")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(GlassTheme.textSecondary)
                            Spacer()
                            Text("\(doneCount)/\(todos.count)")
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                .foregroundColor(doneCount == todos.count ? GlassTheme.appleGreen : GlassTheme.appleBlue)
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(GlassTheme.subtlePillFill(scheme))
                                Capsule()
                                    .fill(doneCount == todos.count ? GlassTheme.appleGreen : GlassTheme.appleBlue)
                                    .frame(width: max(doneCount > 0 ? 6 : 0, geo.size.width * CGFloat(Double(doneCount) / Double(todos.count))))
                            }
                        }
                        .frame(height: 4)
                    }
                    .padding(.top, 2)
                }

                if let brief = workspaceBrief, !brief.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                showFullBrief.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: showFullBrief ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 8.5, weight: .semibold))
                                Text("共识摘要（notes/BRIEF.md）")
                                    .font(.system(size: 10.5, weight: .medium))
                                Spacer()
                            }
                            .foregroundColor(GlassTheme.textSecondary)
                        }
                        .buttonStyle(.plain)

                        Text(brief)
                            .font(.system(size: 11))
                            .foregroundColor(GlassTheme.textSecondary)
                            .lineLimit(showFullBrief ? nil : 4)
                            .lineSpacing(2.5)
                            .textSelection(.enabled)
                    }
                    .padding(.top, 3)
                }
            }
        }
    }

    // MARK: - 2. Participating Colleagues (Subagents & Relay Stats)

    private var colleaguesSection: some View {
        let allStats = colleagueStats
        let visibleStats = showAllColleagues ? allStats : Array(allStats.prefix(3))
        let hiddenCount = max(0, allStats.count - 3)

        return inspectorCard(title: "参与同事（\(allStats.count)）", icon: "person.2.fill") {
            VStack(spacing: 7) {
                ForEach(visibleStats) { stat in
                    HStack(spacing: 8) {
                        ModelBrandAvatarView(
                            agent: stat.agent,
                            fallbackName: stat.name,
                            size: 22,
                            isBusy: stat.isBusy
                        )
                        .equatable()

                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 5) {
                                Text(stat.name)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(GlassTheme.textPrimary)
                                    .lineLimit(1)
                                if stat.isOrchestrator {
                                    Text("总控")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundColor(GlassTheme.appleBlue)
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(GlassTheme.appleBlue.opacity(0.13)))
                                }
                            }
                            Text(stat.modelLabel)
                                .font(.system(size: 10))
                                .foregroundColor(GlassTheme.textSecondary)
                                .help((stat.isPresent ? "当前配置 " : "") + stat.modelLabel + "\n" + stat.activity.detail)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                        VStack(alignment: .trailing, spacing: 1.5) {
                            Text(stat.isBusy ? "进行中" : stat.activity.status)
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .foregroundColor(stat.activity.failures > 0 && stat.activity.replies == 0
                                                 && !stat.isBusy ? GlassTheme.errorTextColor(scheme) : GlassTheme.textSecondary)
                            if let usage = stat.usage, usage.tokens > 0 {
                                let hit = usage.hitRate.map { " · 缓 \(Int(round($0 * 100)))%" } ?? ""
                                let mark = usage.unreported > 0 ? "*" : ""
                                Text("\(UsageDashboardView.formatCompactTokens(usage.tokens))\(mark)\(hit)")
                                    .font(.system(size: 9.5).monospacedDigit())
                                    .foregroundColor(GlassTheme.textSecondary)
                                    .help("本任务已记录的处理量。另有 \(usage.unreported) 次未上报用量。")
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .help(stat.activity.detail)
                    }
                }

                if hiddenCount > 0 {
                    expandToggleButton(
                        isExpanded: showAllColleagues,
                        collapsedLabel: "展开其余 \(hiddenCount) 位同事",
                        expandedLabel: "收起同事列表"
                    ) {
                        withAnimation(.easeOut(duration: 0.18)) {
                            showAllColleagues.toggle()
                        }
                    }
                }
            }
        }
    }

    // MARK: - 3. Deliverable Artifacts

    private var artifactsSection: some View {
        let allArtifacts = artifacts
        let visibleArtifacts = showAllArtifacts ? allArtifacts : Array(allArtifacts.prefix(3))
        let hiddenCount = max(0, allArtifacts.count - 3)

        return inspectorCard(title: "工作区产出（\(allArtifacts.count)）", icon: "doc.on.doc.fill") {
            if allArtifacts.isEmpty {
                Text("当前目录还没有产出文件")
                    .font(.system(size: 11))
                    .foregroundColor(GlassTheme.textTertiary)
            } else {
                VStack(spacing: 5) {
                    ForEach(visibleArtifacts) { item in
                        HStack(spacing: 4) {
                            Button {
                                store.openRoomRelativePath(item.relativePath, in: room)
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: "doc.text")
                                        .font(.system(size: 11))
                                        .foregroundColor(GlassTheme.appleBlue)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.fileName)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundColor(GlassTheme.textPrimary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if let author = item.authorName {
                                            Text("由 \(author) 更新")
                                                .font(.system(size: 9.5))
                                                .foregroundColor(GlassTheme.textTertiary)
                                        }
                                    }
                                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Menu {
                                Button {
                                    store.openRoomRelativePath(item.relativePath, in: room)
                                } label: {
                                    Label("打开文件", systemImage: "doc")
                                }
                                Button {
                                    store.revealRoomRelativePath(item.relativePath, in: room)
                                } label: {
                                    Label("打开所在位置", systemImage: "folder")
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
                        }
                        .padding(.leading, 8)
                        .padding(.trailing, 4)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(GlassTheme.subtlePillFill(scheme).opacity(0.65)))
                        .contextMenu {
                            Button {
                                store.openRoomRelativePath(item.relativePath, in: room)
                            } label: {
                                Label("打开文件", systemImage: "doc")
                            }
                            Button {
                                store.revealRoomRelativePath(item.relativePath, in: room)
                            } label: {
                                Label("打开所在位置", systemImage: "folder")
                            }
                        }
                    }

                    if hiddenCount > 0 {
                        expandToggleButton(
                            isExpanded: showAllArtifacts,
                            collapsedLabel: "展开其余 \(hiddenCount) 个文件",
                            expandedLabel: "收起文件列表"
                        ) {
                            withAnimation(.easeOut(duration: 0.18)) {
                                showAllArtifacts.toggle()
                            }
                        }
                    }

                    HStack {
                        Button("在访达中打开目录") {
                            store.openCurrentRoomFolder()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(GlassTheme.appleBlue)

                        Spacer()

                        if store.canUndoCurrentRoom {
                            Button(action: onShowCheckpoint) {
                                HStack(spacing: 3) {
                                    Text(store.isUndoingInCurrentRoom ? "回退中…" : "检查点回退")
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 8, weight: .semibold))
                                }
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(GlassTheme.appleOrange)
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .disabled(store.isUndoingInCurrentRoom)
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    // MARK: - 4. Input Sources & Galaxy RAG Links

    private var recallSection: some View {
        let selected = Set(room.recallSourceIDs ?? [])
        let available = store.rooms.filter { $0.id != room.id }
        return inspectorCard(title: "跨群引用", icon: "text.quote") {
            Menu {
                ForEach(available) { source in
                    Toggle(source.title, isOn: Binding(
                        get: { selected.contains(source.id) },
                        set: { store.setRecallSource(source.id, for: room.id, enabled: $0) }
                    ))
                }
            } label: {
                Text(selected.isEmpty ? "关闭 · 选择可引用的任务" : "允许引用 \(selected.count) 个任务")
            }
            .disabled(!store.canModifyData || available.isEmpty || store.isRoomBusy(room.id))
            Text(store.isRoomBusy(room.id) ? "请在本群任务结束后调整。" :
                 "仅勾选的任务可向本群成员提供标题与摘要。调整后会新建模型会话，已发送的内容无法撤回。")
                .font(.caption)
                .foregroundColor(GlassTheme.textSecondary)
        }
    }

    private var sourcesSection: some View {
        let allSources = attachedSources
        let related = relatedGalaxyRooms
        let visibleSources = showAllSources ? allSources : Array(allSources.prefix(3))
        let hiddenSourceCount = max(0, allSources.count - 3)

        return inspectorCard(title: "来源与关联记忆", icon: "link") {
            VStack(alignment: .leading, spacing: 8) {
                if allSources.isEmpty && related.isEmpty {
                    Text("拖入参考文件后可在这里查看。关联任务仅供本地浏览。")
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textTertiary)
                } else {
                    if !allSources.isEmpty {
                        Text("参考输入（\(allSources.count)）")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(GlassTheme.textSecondary)
                        ForEach(visibleSources) { card in
                            HStack(spacing: 4) {
                                Button {
                                    store.openFileCard(card)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "paperclip")
                                            .font(.system(size: 10))
                                            .foregroundColor(GlassTheme.textTertiary)
                                        Text(card.fileName)
                                            .font(.system(size: 11))
                                            .foregroundColor(GlassTheme.textPrimary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 0)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Menu {
                                    Button {
                                        store.openFileCard(card)
                                    } label: {
                                        Label("打开文件", systemImage: "doc")
                                    }
                                    Button {
                                        store.revealFileCard(card)
                                    } label: {
                                        Label("打开所在位置", systemImage: "folder")
                                    }
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundColor(GlassTheme.textTertiary)
                                        .frame(width: 20, height: 20)
                                        .contentShape(Circle())
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                            }
                            .contextMenu {
                                Button {
                                    store.openFileCard(card)
                                } label: {
                                    Label("打开文件", systemImage: "doc")
                                }
                                Button {
                                    store.revealFileCard(card)
                                } label: {
                                    Label("打开所在位置", systemImage: "folder")
                                }
                            }
                        }
                        if hiddenSourceCount > 0 {
                            expandToggleButton(
                                isExpanded: showAllSources,
                                collapsedLabel: "展开其余 \(hiddenSourceCount) 个参考文件",
                                expandedLabel: "收起参考文件"
                            ) {
                                withAnimation(.easeOut(duration: 0.18)) {
                                    showAllSources.toggle()
                                }
                            }
                        }
                    }

                    if !related.isEmpty {
                        Text("银河关联任务")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(GlassTheme.textSecondary)
                            .padding(.top, allSources.isEmpty ? 0 : 4)
                        ForEach(related) { link in
                            Button {
                                onJumpToRoom(link.id)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "sparkles")
                                        .font(.system(size: 10))
                                        .foregroundColor(GlassTheme.appleBlue)
                                    Text(link.title)
                                        .font(.system(size: 11))
                                        .foregroundColor(GlassTheme.textPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9))
                                        .foregroundColor(GlassTheme.textTertiary)
                                }
                                .padding(.vertical, 2)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func expandToggleButton(
        isExpanded: Bool,
        collapsedLabel: String,
        expandedLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(isExpanded ? expandedLabel : collapsedLabel)
                    .font(.system(size: 10.5, weight: .medium))
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .foregroundColor(GlassTheme.textSecondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(GlassTheme.subtlePillFill(scheme).opacity(0.55))
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.top, 2)
    }

    private func inspectorCard<Content: View>(title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(GlassTheme.textSecondary)
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(GlassTheme.textSecondary)
            }
            content()
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .adaptiveChatSurface(cornerRadius: 13)
    }

    private func badgePill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundColor(tint)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
    }

    private func reloadWorkspaceSummary() async {
        let (brief, files) = await store.overviewWorkspace(in: room)
        guard !Task.isCancelled else { return }
        workspaceData = (room.id, brief, files)
    }
}
