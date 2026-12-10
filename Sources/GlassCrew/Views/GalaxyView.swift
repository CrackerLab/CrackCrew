import SwiftUI
import GlassCrewCore
import AppKit

/// Apple-style 3-Level Semantic Zoom (LOD) Galaxy Memory & Workspace RAG View.
/// - L0 Macro (zoom < 0.65): Topic Nebulae clusters (stays clean at 50,000+ stars!)
/// - L1 Mid   (0.65..1.35): Main Memory / Task / Skill stars (Quadtree culled)
/// - L2 Close (>= 1.35):    All Document satellites & full local constellations
struct GalaxyView: View {
    @ObservedObject var store: OrchestratorStore
    let onJumpToRoom: (UUID) -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var scheme

    @State private var searchQuery: String = ""
    @State private var searchHits: [GalaxySearchHit] = []
    @State private var activeKindFilter: GalaxyNodeKind? = nil

    @State private var zoom: Double = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero
    @State private var pinchStartZoom: Double = 1.0

    @State private var selectedNode: GalaxyNode? = nil
    @State private var hoveredNodeId: String? = nil
    private var isReindexing: Bool { store.isGalaxyRefreshing }

    @State private var quadtree: GalaxyQuadtree? = nil
    @State private var edgeIndex: GalaxyEdgeIndex?
    @State private var indexedNodes: [String: GalaxyNode] = [:]
    @State private var spatialTask: Task<Void, Never>?
    @State private var searchTask: Task<Void, Never>? = nil

    // Deterministic ambient dust for serene Apple Astronomy feel
    private let dustSeeds: [(x: Double, y: Double, r: Double, a: Double)] = {
        var out: [(Double, Double, Double, Double)] = []
        var s: UInt64 = 0x517CC1B727220A95
        func nextUnit() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double((s >> 33) & 0x7FFFFFFF) / Double(0x7FFFFFFF)
        }
        for _ in 0..<180 {
            out.append((nextUnit(), nextUnit(), 0.7 + nextUnit() * 1.4, 0.14 + nextUnit() * 0.42))
        }
        return out
    }()

    private var snapshot: GalaxySnapshot {
        store.galaxySnapshot
    }

    private var lodStageLabel: String {
        if snapshot.nodes.count > 24 && zoom < 0.65 {
            return "远景 · 星云团视图"
        } else if zoom < 1.35 {
            return "中景 · 主星与记忆"
        } else {
            return "近景 · 全量文档星轨"
        }
    }

    var body: some View {
        ZStack {
            celestialBackdrop

            // High-performance native SwiftUI Canvas + Quadtree viewport culling
            GeometryReader { geo in
                let size = geo.size
                Canvas { context, canvasSize in
                    drawGalaxy(in: &context, size: canvasSize)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            panOffset = CGSize(
                                width: dragStartOffset.width + value.translation.width,
                                height: dragStartOffset.height + value.translation.height
                            )
                        }
                        .onEnded { _ in
                            dragStartOffset = panOffset
                        }
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { val in
                            zoom = min(3.6, max(0.32, pinchStartZoom * Double(val)))
                        }
                        .onEnded { _ in
                            pinchStartZoom = zoom
                        }
                )
                .onTapGesture { location in
                    handleCanvasTap(at: location, in: size)
                }
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        hoveredNodeId = hitTestNode(at: loc, in: size)?.id
                    case .ended:
                        hoveredNodeId = nil
                    }
                }
            }
            .ignoresSafeArea()

            // Top Floating Apple Liquid Glass Bar: Back + Hybrid Search + Filter Chips
            VStack(spacing: 10) {
                topGalaxyHUD
                    .padding(.horizontal, 18)
                    .padding(.top, 14)

                // Live Hybrid RAG Search Results Dropdown
                if !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                    searchResultsCard
                        .padding(.horizontal, 18)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                Spacer()

                // Bottom HUD: Stats & LOD indicator on left, Zoom controls on right
                bottomGalaxyHUD
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
            }

            // Right Floating Liquid Glass Star Inspector Card (appears only when a star is selected)
            if let node = selectedNode {
                HStack {
                    Spacer()
                    starInspectorCard(node)
                        .padding(.trailing, 18)
                        .padding(.vertical, 72)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .animation(.spring(response: 0.30, dampingFraction: 0.86), value: selectedNode?.id)
        .animation(.easeOut(duration: 0.18), value: searchHits.count)
        .onAppear {
            rebuildQuadtree()
            let indexedTaskCount = snapshot.nodes.filter { $0.kind == .task }.count
            if !isReindexing && (snapshot.nodes.isEmpty || indexedTaskCount != store.rooms.count) {
                triggerReindex()
            }
        }
        .onChange(of: snapshot.indexedAt) { _, _ in
            rebuildQuadtree()
            if let sel = selectedNode, !snapshot.nodes.contains(where: { $0.id == sel.id }) {
                selectedNode = nil
            }
        }
        .onChange(of: searchQuery) { _, newVal in
            runDebouncedSearch(newVal)
        }
    }

    // MARK: - Apple Adaptive Celestial Backdrop (Light Maps Astronomy / Dark VisionOS Night)

    private var celestialBackdrop: some View {
        ZStack {
            if scheme == .dark {
                LinearGradient(
                    colors: [
                        Color(red: 0.055, green: 0.068, blue: 0.105),
                        Color(red: 0.075, green: 0.088, blue: 0.130),
                        Color(red: 0.045, green: 0.052, blue: 0.082)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.965, green: 0.973, blue: 0.992),
                        Color(red: 0.945, green: 0.955, blue: 0.980),
                        Color(red: 0.925, green: 0.938, blue: 0.968)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
        .ignoresSafeArea()
    }

    // MARK: - Top Floating Liquid Glass Search & Filter HUD

    private var topGalaxyHUD: some View {
        GlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                Button(action: onClose) {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("返回群聊")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundColor(GlassTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                // Center: Hybrid RAG Search Capsule
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)

                    TextField("搜索全部历史记忆、任务与文档（关键词 + 语义 + 星轨关联）", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .foregroundColor(GlassTheme.textPrimary)
                        .frame(minWidth: 260, maxWidth: 380)

                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                            searchHits = []
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundColor(GlassTheme.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 32)
                .liquidGlassCapsule(interactive: false)

                Spacer(minLength: 8)

                // Right: Single Liquid Glass Filter Dropdown Capsule (never clips into single chars!) + Reindex Button
                galaxyFilterDropdownCapsule

                Button {
                    triggerReindex()
                } label: {
                    Group {
                        if isReindexing {
                            ProgressView().controlSize(.mini).scaleEffect(0.75)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(GlassTheme.textSecondary)
                        }
                    }
                    .frame(width: 32, height: 32)
                    .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .help("重新扫描并更新本地 SQLite 混合索引")
            }
        }
    }

    private var galaxyFilterDropdownCapsule: some View {
        let totalCount = snapshot.nodes.count
        return Menu {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    activeKindFilter = nil
                }
            } label: {
                let title = "全部类型（\(totalCount)）"
                if activeKindFilter == nil {
                    Label(title, systemImage: "checkmark")
                } else {
                    Text(title)
                }
            }

            Divider()

            ForEach(GalaxyNodeKind.allCases) { kind in
                let count = snapshot.nodes.filter { $0.kind == kind }.count
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        activeKindFilter = kind
                    }
                } label: {
                    let title = "\(kind.displayName) · \(kind.briefDescription)（\(count)）"
                    if activeKindFilter == kind {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if let active = activeKindFilter {
                    Circle()
                        .fill(active.accent.color)
                        .frame(width: 7, height: 7)
                    Text(active.displayName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(GlassTheme.textPrimary)
                        .lineLimit(1)
                } else {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)
                    Text("全部类型")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(GlassTheme.textPrimary)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(GlassTheme.textTertiary)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .liquidGlassCapsule(interactive: true)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: true, vertical: false)
        .help("按星点类型筛选（全部 / 长期记忆 / 任务群 / 工作文档 / 共享 Skill）")
    }

    // MARK: - Live Hybrid RRF + PPR Search Dropdown

    private var searchResultsCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            if searchHits.isEmpty {
                Text("未找到直接匹配的星点，可尝试更短关键词或点击右上角刷新索引。")
                    .font(.system(size: 12))
                    .foregroundColor(GlassTheme.textSecondary)
                    .padding(12)
            } else {
                ForEach(searchHits.prefix(6)) { hit in
                    Button {
                        focusOnNode(hit.node)
                        searchQuery = ""
                        searchHits = []
                    } label: {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(colorForKind(hit.node.kind))
                                .frame(width: 7, height: 7)

                            VStack(alignment: .leading, spacing: 1.5) {
                                HStack(spacing: 6) {
                                    Text(hit.node.title)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundColor(GlassTheme.textPrimary)
                                        .lineLimit(1)
                                    Text(hit.node.kind.displayName)
                                        .font(.system(size: 10))
                                        .foregroundColor(GlassTheme.textTertiary)
                                }
                                Text(hit.node.summary)
                                    .font(.system(size: 11))
                                    .foregroundColor(GlassTheme.textSecondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 8)

                            Text(hit.matchSource)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(GlassTheme.appleBlue)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(GlassTheme.appleBlue.opacity(0.12)))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(6)
        .frame(maxWidth: 520)
        .liquidGlassCard(cornerRadius: 16, interactive: false)
    }

    // MARK: - Right Floating Star Inspector Card

    private func starInspectorCard(_ node: GalaxyNode) -> some View {
        let neighbors = connectedNeighbors(of: node)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(colorForKind(node.kind))
                        .frame(width: 8, height: 8)
                    Text(node.kind.displayName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)
                    Text("·")
                        .foregroundColor(GlassTheme.textTertiary)
                    Text(node.clusterLabel)
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textTertiary)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    selectedNode = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(GlassTheme.textSecondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(GlassTheme.subtlePillFill(scheme)))
                }
                .buttonStyle(.plain)
            }

            Text(node.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(GlassTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            Text(node.summary)
                .font(.system(size: 12.5))
                .foregroundColor(GlassTheme.textSecondary)
                .lineSpacing(3.5)
                .textSelection(.enabled)

            if !neighbors.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("关联星轨（\(neighbors.count)）")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(GlassTheme.textTertiary)

                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(neighbors.prefix(8), id: \.node.id) { item in
                                Button {
                                    focusOnNode(item.node)
                                } label: {
                                    HStack(spacing: 7) {
                                        Circle()
                                            .fill(colorForKind(item.node.kind))
                                            .frame(width: 6, height: 6)
                                        Text(item.node.title)
                                            .font(.system(size: 12))
                                            .foregroundColor(GlassTheme.textPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(item.relation)
                                            .font(.system(size: 10))
                                            .foregroundColor(GlassTheme.textTertiary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(GlassTheme.subtlePillFill(scheme))
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                }
            }

            HStack(spacing: 8) {
                if let ridStr = node.roomId, let rid = UUID(uuidString: ridStr) {
                    Button {
                        onJumpToRoom(rid)
                    } label: {
                        Text("跳回任务群")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
                    }
                    .buttonStyle(.plain)
                }

                if let path = node.filePath {
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    } label: {
                        Text("打开原文件")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(GlassTheme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 4)
        }
        .padding(16)
        .frame(width: 300)
        .liquidGlassCard(cornerRadius: 20, interactive: false)
    }

    // MARK: - Bottom Telemetry & Zoom Controls

    private var bottomGalaxyHUD: some View {
        HStack {
            HStack(spacing: 8) {
                Text("\(snapshot.nodes.count) 颗星 · \(snapshot.edges.count) 条星轨 · \(snapshot.clusters.count) 个星云")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundColor(GlassTheme.textSecondary)
                Text("·")
                    .foregroundColor(GlassTheme.textTertiary)
                Text(lodStageLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(GlassTheme.textPrimary)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .liquidGlassCapsule(interactive: false)

            Spacer()

            HStack(spacing: 2) {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        zoom = max(0.35, zoom / 1.35)
                        pinchStartZoom = zoom
                    }
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textSecondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        zoom = 1.0
                        pinchStartZoom = 1.0
                        panOffset = .zero
                        dragStartOffset = .zero
                    }
                } label: {
                    Text("\(Int(zoom * 100))%")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundColor(GlassTheme.textPrimary)
                        .frame(width: 42, height: 28)
                }
                .buttonStyle(.plain)
                .help("重置居中视野")

                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        zoom = min(3.5, zoom * 1.35)
                        pinchStartZoom = zoom
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textSecondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)
            .frame(height: 30)
            .liquidGlassCapsule(interactive: false)
        }
    }

    // MARK: - 120fps Canvas Rendering (3-Level Apple Maps Semantic Zoom + Quadtree Culling)

    private func worldToScreen(_ wx: Double, _ wy: Double, size: CGSize) -> CGPoint {
        CGPoint(
            x: size.width * 0.5 + panOffset.width + wx * zoom,
            y: size.height * 0.5 + panOffset.height + wy * zoom
        )
    }

    private func screenToWorld(_ pt: CGPoint, size: CGSize) -> (Double, Double) {
        (
            (Double(pt.x) - Double(size.width) * 0.5 - Double(panOffset.width)) / zoom,
            (Double(pt.y) - Double(size.height) * 0.5 - Double(panOffset.height)) / zoom
        )
    }

    private func drawGalaxy(in context: inout GraphicsContext, size: CGSize) {
        let isDark = (scheme == .dark)

        // 1. Subtle Apple Astronomy ambient background dust
        for d in dustSeeds {
            let pt = CGPoint(x: d.x * size.width, y: d.y * size.height)
            let rect = CGRect(x: pt.x - d.r, y: pt.y - d.r, width: d.r * 2, height: d.r * 2)
            let dustColor = isDark
                ? Color(white: 0.92, opacity: d.a * 0.65)
                : Color(red: 0.30, green: 0.36, blue: 0.50, opacity: d.a * 0.25)
            context.fill(Path(ellipseIn: rect), with: .color(dustColor))
        }

        // 2. Soft Topic Nebulae Clouds (always gentle in background; primary interactive layer at L0 macro zoom)
        let isMacroLOD = snapshot.nodes.count > 24 && zoom < 0.65
        for cluster in snapshot.clusters {
            let center = worldToScreen(cluster.centerX, cluster.centerY, size: size)
            let r = max(36.0, cluster.radius * zoom)
            if center.x + r < -40 || center.x - r > size.width + 40 || center.y + r < -40 || center.y - r > size.height + 40 {
                continue
            }
            let cColor = clusterColor(cluster.colorIndex)
            let grad = Gradient(colors: [
                cColor.opacity(isMacroLOD ? (isDark ? 0.26 : 0.16) : (isDark ? 0.11 : 0.07)),
                cColor.opacity(0.0)
            ])
            let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
            context.fill(
                Path(ellipseIn: rect),
                with: .radialGradient(grad, center: center, startRadius: 2, endRadius: r)
            )

            // Draw cluster title cleanly in Macro LOD or subtle faint header in Mid LOD
            if isMacroLOD || zoom < 1.15 {
                let titleText = isMacroLOD ? "\(cluster.label) (\(cluster.nodeCount))" : cluster.label
                let labelColor = isDark
                    ? Color(white: 1.0, opacity: isMacroLOD ? 0.88 : 0.34)
                    : Color(white: 0.10, opacity: isMacroLOD ? 0.82 : 0.32)
                let resolved = context.resolve(
                    Text(titleText)
                        .font(.system(size: isMacroLOD ? 12.5 : 10.5, weight: isMacroLOD ? .semibold : .medium))
                        .foregroundColor(labelColor)
                )
                let labelPos = CGPoint(x: center.x, y: isMacroLOD ? center.y : center.y - r * 0.72)
                context.draw(resolved, at: labelPos, anchor: .center)
            }
        }

        // At L0 Macro Zoom with huge corpora, stop here so 50,000 stars stay crystal-clear!
        if isMacroLOD { return }

        // 3. Quadtree Viewport Culling (max ~190 stars rendered per frame -> 120fps at 50k stars!)
        let topLeft = screenToWorld(CGPoint(x: -60, y: -60), size: size)
        let bottomRight = screenToWorld(CGPoint(x: size.width + 60, y: size.height + 60), size: size)
        let viewRect = GalaxyQuadtree.Rect(
            minX: min(topLeft.0, bottomRight.0),
            minY: min(topLeft.1, bottomRight.1),
            maxX: max(topLeft.0, bottomRight.0),
            maxY: max(topLeft.1, bottomRight.1)
        )

        var visibleNodes = quadtree?.query(in: viewRect, limit: 190) ?? Array(snapshot.nodes.prefix(190))
        if let filter = activeKindFilter {
            visibleNodes = visibleNodes.filter { $0.kind == filter }
        }
        // In Mid LOD with large datasets, prioritize main Memory/Task/Skill stars over minor docs
        if snapshot.nodes.count > 80 && zoom < 1.35 {
            visibleNodes = visibleNodes.filter { $0.kind != .doc || $0.importance >= 1.2 || $0.id == selectedNode?.id }
        }

        let visibleMap = Dictionary(uniqueKeysWithValues: visibleNodes.map { ($0.id, $0) })
        let focusId = hoveredNodeId ?? selectedNode?.id
        var focusNeighbors: Set<String> = []
        if let fId = focusId {
            focusNeighbors.insert(fId)
            for e in edgeIndex?.incident(to: fId) ?? snapshot.edges {
                if e.sourceId == fId { focusNeighbors.insert(e.targetId) }
                if e.targetId == fId { focusNeighbors.insert(e.sourceId) }
            }
        }

        // 4. Draw Constellation Edges
        for edge in edgeIndex?.visible(Set(visibleMap.keys)) ?? snapshot.edges {
            guard let a = visibleMap[edge.sourceId], let b = visibleMap[edge.targetId] else { continue }
            let pa = worldToScreen(a.posX, a.posY, size: size)
            let pb = worldToScreen(b.posX, b.posY, size: size)
            let isHighlighted = focusId != nil && (edge.sourceId == focusId || edge.targetId == focusId)

            var path = Path()
            path.move(to: pa)
            path.addLine(to: pb)

            if isHighlighted {
                let col = colorForKind(a.kind)
                context.stroke(path, with: .color(col.opacity(isDark ? 0.78 : 0.65)), lineWidth: 1.5)
            } else {
                let alpha = focusId == nil ? (isDark ? 0.14 : 0.13) : (isDark ? 0.05 : 0.045)
                let baseCol = isDark ? Color(white: 0.85, opacity: alpha) : Color(red: 0.25, green: 0.30, blue: 0.42, opacity: alpha)
                context.stroke(path, with: .color(baseCol), lineWidth: 0.75)
            }
        }

        // 5. Draw Knowledge Stars & Clean Adaptive Labels
        let showAllLabels = visibleNodes.count <= 42 || zoom >= 1.30
        for node in visibleNodes {
            let pt = worldToScreen(node.posX, node.posY, size: size)
            let isFocus = node.id == focusId
            let isRelated = focusId == nil || focusNeighbors.contains(node.id)
            let baseRadius = min(10.5, max(4.2, (4.2 + node.importance * 2.1) * min(1.25, max(0.85, zoom))))
            let r = isFocus ? baseRadius + 2.0 : baseRadius
            let col = colorForKind(node.kind)
            let dimAlpha: Double = isRelated ? 1.0 : 0.24

            // Soft star optical halo
            let haloR = r * (isFocus ? 3.2 : 2.1)
            let haloRect = CGRect(x: pt.x - haloR, y: pt.y - haloR, width: haloR * 2, height: haloR * 2)
            let haloGrad = Gradient(colors: [col.opacity((isDark ? 0.45 : 0.28) * dimAlpha), col.opacity(0.0)])
            context.fill(Path(ellipseIn: haloRect), with: .radialGradient(haloGrad, center: pt, startRadius: 1, endRadius: haloR))

            // Core star orb
            let coreRect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
            context.fill(Path(ellipseIn: coreRect), with: .color(col.opacity(dimAlpha)))

            // Crisp specular lens pinpoint
            let specR = max(1.3, r * 0.28)
            let specRect = CGRect(x: pt.x - r * 0.32 - specR * 0.5, y: pt.y - r * 0.32 - specR * 0.5, width: specR * 2, height: specR * 2)
            context.fill(Path(ellipseIn: specRect), with: .color(Color(white: 1.0, opacity: 0.85 * dimAlpha)))

            // Clean SF Pro label (never overlaps into mud at high node counts)
            if isFocus || (isRelated && (showAllLabels || node.importance >= 1.35)) {
                let textCol = isDark
                    ? Color(white: 1.0, opacity: isFocus ? 0.96 : 0.78 * dimAlpha)
                    : Color(white: 0.10, opacity: isFocus ? 0.94 : 0.78 * dimAlpha)
                let label = context.resolve(
                    Text(String(node.title.prefix(16)))
                        .font(.system(size: isFocus ? 12 : 11, weight: isFocus ? .semibold : .regular))
                        .foregroundColor(textCol)
                )
                context.draw(label, at: CGPoint(x: pt.x, y: pt.y + r + 11), anchor: .center)
            }
        }
    }

    // MARK: - Interaction Helpers

    private func handleCanvasTap(at location: CGPoint, in size: CGSize) {
        // In Macro LOD, tapping a cluster smoothly zooms into that nebula!
        if snapshot.nodes.count > 24 && zoom < 0.65 {
            for cluster in snapshot.clusters {
                let cPt = worldToScreen(cluster.centerX, cluster.centerY, size: size)
                let dist = hypot(Double(location.x - cPt.x), Double(location.y - cPt.y))
                if dist <= max(44.0, cluster.radius * zoom) {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.85)) {
                        zoom = 1.25
                        pinchStartZoom = 1.25
                        panOffset = CGSize(width: -cluster.centerX * zoom, height: -cluster.centerY * zoom)
                        dragStartOffset = panOffset
                    }
                    return
                }
            }
            return
        }

        if let hit = hitTestNode(at: location, in: size) {
            selectedNode = hit
        } else {
            selectedNode = nil
        }
    }

    private func hitTestNode(at location: CGPoint, in size: CGSize) -> GalaxyNode? {
        guard !(snapshot.nodes.count > 24 && zoom < 0.65) else { return nil }
        let (wx, wy) = screenToWorld(location, size: size)
        let hitRadiusWorld = 24.0 / zoom
        let rect = GalaxyQuadtree.Rect(
            minX: wx - hitRadiusWorld, minY: wy - hitRadiusWorld,
            maxX: wx + hitRadiusWorld, maxY: wy + hitRadiusWorld
        )
        let candidates = quadtree?.query(in: rect, limit: 24) ?? snapshot.nodes
        var best: GalaxyNode? = nil
        var bestDist = 22.0
        for node in candidates {
            if let filter = activeKindFilter, node.kind != filter { continue }
            let pt = worldToScreen(node.posX, node.posY, size: size)
            let d = hypot(Double(location.x - pt.x), Double(location.y - pt.y))
            if d < bestDist {
                bestDist = d
                best = node
            }
        }
        return best
    }

    private func focusOnNode(_ node: GalaxyNode) {
        selectedNode = node
        withAnimation(.spring(response: 0.42, dampingFraction: 0.85)) {
            zoom = max(zoom, 1.45)
            pinchStartZoom = zoom
            panOffset = CGSize(width: -node.posX * zoom, height: -node.posY * zoom)
            dragStartOffset = panOffset
        }
    }

    private func connectedNeighbors(of node: GalaxyNode) -> [(node: GalaxyNode, relation: String)] {
        let map = indexedNodes.isEmpty
            ? Dictionary(snapshot.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) : indexedNodes
        var out: [(GalaxyNode, String)] = []
        for e in edgeIndex?.incident(to: node.id) ?? snapshot.edges {
            if e.sourceId == node.id, let target = map[e.targetId] {
                out.append((target, e.relation))
            } else if e.targetId == node.id, let src = map[e.sourceId] {
                out.append((src, e.relation))
            }
        }
        return out
    }

    private func rebuildQuadtree() {
        spatialTask?.cancel()
        let current = snapshot
        quadtree = nil
        edgeIndex = nil
        indexedNodes = [:]
        let build = Task.detached(priority: .utility) {
            let tree = GalaxyQuadtree(
                bounds: .init(minX: -5000, minY: -5000, maxX: 5000, maxY: 5000), nodes: current.nodes
            )
            let map = Dictionary(current.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return (tree, GalaxyEdgeIndex(edges: current.edges), map)
        }
        spatialTask = Task {
            let (tree, index, map) = await build.value
            guard !Task.isCancelled, snapshot.indexedAt == current.indexedAt else { return }
            quadtree = tree
            edgeIndex = index
            indexedNodes = map
        }
    }

    private func triggerReindex() {
        store.refreshGalaxyIndexInBackground()
    }

    private func runDebouncedSearch(_ q: String) {
        searchTask?.cancel()
        let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchHits = []
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let hits = await GalaxyRAGEngine.shared.searchAsync(query: trimmed, limit: 8)
            guard !Task.isCancelled else { return }
            self.searchHits = hits
        }
    }

    private func colorForKind(_ kind: GalaxyNodeKind) -> Color {
        switch kind {
        case .memory: return GlassTheme.userBubbleBlue(scheme)
        case .task: return GlassTheme.appleGreen
        case .doc: return scheme == .dark ? Color(red: 0.459, green: 0.451, blue: 1.000) : Color(red: 0.345, green: 0.337, blue: 0.839)
        case .skill: return GlassTheme.appleOrange
        }
    }

    private func clusterColor(_ idx: Int) -> Color {
        let palette: [Color] = [
            GlassTheme.appleBlue,
            GlassTheme.appleGreen,
            Color(red: 0.459, green: 0.451, blue: 1.000),
            GlassTheme.appleOrange,
            Color(red: 0.749, green: 0.353, blue: 0.949),
            Color(red: 0.20, green: 0.72, blue: 0.85)
        ]
        return palette[abs(idx) % palette.count]
    }
}
