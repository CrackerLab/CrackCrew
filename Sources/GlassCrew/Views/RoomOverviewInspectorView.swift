import SwiftUI
import AppKit

/// Codex / Antigravity-inspired slide-out Task Overview Inspector (⌘I).
/// 100% local, zero extra LLM calls — summarizes Goal/Todo/Brief, participating AI colleagues,
/// input sources & Galaxy RAG links, and workspace deliverable artifacts.
struct RoomOverviewInspectorView: View {
    @ObservedObject var store: OrchestratorStore
    let room: TaskRoom
    let onClose: () -> Void
    let onJumpToRoom: (UUID) -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var workspaceBrief: String?
    @State private var visibleFiles: [String] = []
    @State private var showFullBrief = false
    @State private var showAllColleagues = false
    @State private var showAllArtifacts = false
    @State private var showAllSources = false

    private struct ColleagueStat: Identifiable {
        let id: String
        let agent: AgentConfig?
        let name: String
        let modelLabel: String
        let turns: Int
        let durationSeconds: Double
        let totalTokens: Int
        let cacheHitRate: Double
        let isOrchestrator: Bool
        let isBusy: Bool
    }

    private struct ArtifactSummary: Identifiable {
        var id: String { relativePath }
        let fileName: String
        let relativePath: String
        let authorName: String?
        let sizeBytes: Int64?
    }

    private struct RelatedRoomLink: Identifiable {
        let id: UUID
        let title: String
        let kindLabel: String
    }

    private var colleagueStats: [ColleagueStat] {
        let roomMessages = room.messages.filter { $0.senderType == .agent }
        let roomUsage = store.usageEntries.filter { $0.roomId == room.id }
        let activeOrchId = store.activeOrchestrator?.id
        let roster = store.members(in: room)

        var seenIds: [String] = []
        for m in roomMessages {
            if let aid = m.agentId, !seenIds.contains(aid) { seenIds.append(aid) }
        }
        for member in roster where !seenIds.contains(member.id) {
            seenIds.append(member.id)
        }

        return seenIds.map { aid in
            let agent = store.agents.first(where: { $0.id == aid })
            let msgs = roomMessages.filter { $0.agentId == aid }
            let entries = roomUsage.filter { $0.agentId == aid }
            let dur = msgs.compactMap(\.durationSeconds).reduce(0, +)
            let tokens = entries.map { $0.usage.effectiveTotalTokens }.reduce(0, +)
            let inp = entries.map { $0.usage.inputTokens }.reduce(0, +)
            let cached = entries.map { $0.usage.cacheReadTokens }.reduce(0, +)
            let hitRate = inp > 0 ? Double(cached) / Double(inp) : 0

            let lastResolved = msgs.last?.resolvedModel
            let lastEffort = msgs.last?.resolvedReasoningEffort
            let modelLabel: String = {
                if let resolved = lastResolved, !resolved.isEmpty {
                    let base = ModelCatalogService.shared.friendlyLabel(for: resolved, driver: agent?.driver)
                    if let effort = lastEffort, !effort.isEmpty {
                        return "\(base) · \(ModelCatalogService.effortShortBadge(effort))"
                    }
                    return base
                }
                if let agent {
                    return store.effectiveModelDisplay(for: agent).shortLabel
                }
                return "默认模型"
            }()

            return ColleagueStat(
                id: aid,
                agent: agent,
                name: agent?.name ?? msgs.last?.senderName ?? aid,
                modelLabel: modelLabel,
                turns: msgs.count,
                durationSeconds: dur,
                totalTokens: tokens,
                cacheHitRate: hitRate,
                isOrchestrator: aid == activeOrchId,
                isBusy: store.runtimeStates[aid]?.isBusy == true
            )
        }
    }

    private var attachedSources: [FileCardItem] {
        var seen = Set<String>()
        var out: [FileCardItem] = []
        for msg in room.messages where msg.senderType == .system {
            for card in msg.fileCards where seen.insert(card.relativePath).inserted {
                out.append(card)
            }
        }
        return out
    }

    private var artifacts: [ArtifactSummary] {
        var byPath: [String: (author: String?, size: Int64?)] = [:]
        var orderedPaths: [String] = []
        for msg in room.messages.reversed() where msg.senderType == .agent {
            for card in msg.fileCards {
                if byPath[card.relativePath] == nil {
                    byPath[card.relativePath] = (msg.senderName, card.sizeBytes)
                    orderedPaths.append(card.relativePath)
                }
            }
        }
        for path in visibleFiles where byPath[path] == nil {
            if !attachedSources.contains(where: { $0.relativePath == path }) {
                byPath[path] = (nil, nil)
                orderedPaths.append(path)
            }
        }
        return orderedPaths.map { path in
            let meta = byPath[path]
            return ArtifactSummary(
                fileName: (path as NSString).lastPathComponent,
                relativePath: path,
                authorName: meta?.author,
                sizeBytes: meta?.size
            )
        }
    }

    private var relatedGalaxyRooms: [RelatedRoomLink] {
        let snap = store.galaxySnapshot
        let selfNodeId = "room:\(room.id.uuidString)"
        let neighborIds = snap.edges.compactMap { edge -> String? in
            if edge.sourceId == selfNodeId { return edge.targetId }
            if edge.targetId == selfNodeId { return edge.sourceId }
            return nil
        }
        let nodeById = Dictionary(uniqueKeysWithValues: snap.nodes.map { ($0.id, $0) })
        var seenRooms = Set<UUID>([room.id])
        var links: [RelatedRoomLink] = []
        for nid in neighborIds {
            guard let node = nodeById[nid],
                  let ridStr = node.roomId,
                  let rid = UUID(uuidString: ridStr),
                  seenRooms.insert(rid).inserted,
                  let targetRoom = store.rooms.first(where: { $0.id == rid }) else { continue }
            links.append(RelatedRoomLink(id: rid, title: targetRoom.title, kindLabel: node.kind.displayName))
            if links.count >= 5 { break }
        }
        return links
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
                    sourcesSection
                }
                .padding(12)
            }
        }
        .frame(width: 300)
        .background(GlassTheme.detailCanvasBackground(scheme))
        .overlay(
            Rectangle()
                .fill(GlassTheme.hairline(scheme))
                .frame(width: 0.5),
            alignment: .leading
        )
        .task(id: "\(room.id.uuidString)-\(room.messages.count)-\(room.updatedAt.timeIntervalSince1970)") {
            await reloadWorkspaceSummary()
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

                HStack(spacing: 6) {
                    badgePill(store.permissionMode.shortTitle + "沙盒", tint: GlassTheme.appleBlue)
                    badgePill("约 \(ctx.formattedTokens) tok", tint: GlassTheme.textSecondary)
                    badgePill("\(ctx.activeMessageCount) 轮", tint: GlassTheme.textSecondary)
                }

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
                                .foregroundColor(GlassTheme.textTertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                        VStack(alignment: .trailing, spacing: 1.5) {
                            if stat.turns > 0 {
                                Text("\(stat.turns) 轮 · \(String(format: "%.0fs", stat.durationSeconds))")
                                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                    .foregroundColor(GlassTheme.textSecondary)
                                if stat.totalTokens > 0 {
                                    Text("\(UsageDashboardView.formatCompactTokens(stat.totalTokens)) · 缓\(Int(round(stat.cacheHitRate * 100)))%")
                                        .font(.system(size: 9.5).monospacedDigit())
                                        .foregroundColor(GlassTheme.textTertiary)
                                }
                            } else {
                                Text("待命")
                                    .font(.system(size: 10))
                                    .foregroundColor(GlassTheme.textTertiary)
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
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
                        Button {
                            let url = WorkspaceManager.shared.roomDirectory(for: room).appendingPathComponent(item.relativePath)
                            NSWorkspace.shared.open(url)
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
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundColor(GlassTheme.textTertiary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(GlassTheme.subtlePillFill(scheme).opacity(0.65)))
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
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
                            Menu {
                                Button("撤回文件 + 本轮对话") {
                                    store.undoLastRoundInCurrentRoom(includeChatTurn: true)
                                }
                                Button("仅撤回文件改动") {
                                    store.undoLastRoundInCurrentRoom(includeChatTurn: false)
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Text(store.isUndoingInCurrentRoom ? "回退中…" : "检查点回退")
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 8, weight: .semibold))
                                }
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(GlassTheme.appleOrange)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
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

    private var sourcesSection: some View {
        let allSources = attachedSources
        let visibleSources = showAllSources ? allSources : Array(allSources.prefix(3))
        let hiddenSourceCount = max(0, allSources.count - 3)

        return inspectorCard(title: "来源与关联记忆", icon: "link") {
            VStack(alignment: .leading, spacing: 8) {
                if allSources.isEmpty && relatedGalaxyRooms.isEmpty {
                    Text("拖入参考文件或跨群召回历史记忆后，来源会集中展示在这里。")
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textTertiary)
                } else {
                    if !allSources.isEmpty {
                        Text("参考输入（\(allSources.count)）")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(GlassTheme.textSecondary)
                        ForEach(visibleSources) { card in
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
                                    Spacer()
                                }
                            }
                            .buttonStyle(.plain)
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

                    if !relatedGalaxyRooms.isEmpty {
                        Text("银河关联任务")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(GlassTheme.textSecondary)
                            .padding(.top, attachedSources.isEmpty ? 0 : 4)
                        ForEach(relatedGalaxyRooms) { link in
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
        let brief = await WorkspaceManager.shared.readWorkspaceBriefAsync(in: room, limit: 1200)
        let files = await WorkspaceManager.shared.listVisibleFilesAsync(in: room)
        await MainActor.run {
            workspaceBrief = brief
            visibleFiles = files
        }
    }
}
