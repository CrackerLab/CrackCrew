import SwiftUI
import GlassCrewCore
import Charts

enum UsageDashboardTab: String, CaseIterable, Identifiable {
    case byModel
    case byRoom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .byModel: return "按模型统计"
        case .byRoom: return "按对话统计"
        }
    }
}

enum UsageTimeRange: String, CaseIterable, Identifiable {
    case today
    case last7Days
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: return "今日"
        case .last7Days: return "近 7 天"
        case .all: return "全部"
        }
    }

    func cutoffDate(calendar: Calendar, today: Date) -> Date? {
        switch self {
        case .today:
            return today
        case .last7Days:
            return calendar.date(byAdding: .day, value: -6, to: today)
        case .all:
            return nil
        }
    }
}

/// Transparent per-1M-token USD reference rates (used only when CLI doesn't report exact cost; free models always $0).
enum ModelPricingEstimator {
    struct Rates {
        let inputPer1M: Double
        let cacheReadPer1M: Double
        let outputPer1M: Double
    }

    static func rates(for modelId: String, driver: DriverType, isFreePool: Bool) -> Rates {
        if isFreePool || modelId.lowercased().hasPrefix("opencode/") || modelId.lowercased().contains("-free") {
            return Rates(inputPer1M: 0, cacheReadPer1M: 0, outputPer1M: 0)
        }
        let lower = modelId.lowercased()
        if lower.contains("deepseek") {
            // DeepSeek V3/V4 reference API pricing (~$0.28 in / $0.028 cache / $0.42–1.10 out)
            return lower.contains("pro") || lower.contains("reasoner")
                ? Rates(inputPer1M: 0.55, cacheReadPer1M: 0.07, outputPer1M: 2.19)
                : Rates(inputPer1M: 0.27, cacheReadPer1M: 0.03, outputPer1M: 1.10)
        }
        if lower.contains("claude-opus") {
            return Rates(inputPer1M: 15.0, cacheReadPer1M: 1.50, outputPer1M: 75.0)
        }
        if lower.contains("claude-sonnet") || lower.contains("claude") {
            return Rates(inputPer1M: 3.0, cacheReadPer1M: 0.30, outputPer1M: 15.0)
        }
        if lower.contains("hydrogen") || lower.contains("flash") || lower.contains("mini") || lower.contains("luna") {
            return Rates(inputPer1M: 0.30, cacheReadPer1M: 0.075, outputPer1M: 1.20)
        }
        if lower.contains("carbon") || lower.contains("astra") || lower.contains("terra") {
            return Rates(inputPer1M: 1.25, cacheReadPer1M: 0.31, outputPer1M: 5.0)
        }
        if lower.contains("neon") || lower.contains("gemini") {
            return Rates(inputPer1M: 2.00, cacheReadPer1M: 0.20, outputPer1M: 12.0)
        }
        if lower.contains("gpt") || driver == .codexCLI {
            return Rates(inputPer1M: 2.50, cacheReadPer1M: 0.25, outputPer1M: 10.0)
        }
        if lower.contains("minimax") {
            return Rates(inputPer1M: 0.30, cacheReadPer1M: 0.03, outputPer1M: 1.20)
        }
        return Rates(inputPer1M: 1.00, cacheReadPer1M: 0.10, outputPer1M: 4.00)
    }

    static func estimateCostUSD(for entry: UsageLedgerEntry) -> (actualUSD: Double, savedByCacheUSD: Double) {
        if entry.isFreePool || entry.modelId.lowercased().hasPrefix("opencode/") {
            return (0, 0)
        }
        let r = rates(for: entry.modelId, driver: entry.driver, isFreePool: entry.isFreePool)
        let uncached = Double(entry.usage.uncachedInputTokens) / 1_000_000.0
        let cached = Double(entry.usage.cacheReadTokens) / 1_000_000.0
        let out = Double(entry.usage.outputTokens) / 1_000_000.0

        let estActual: Double
        if let reported = entry.usage.costUSD, reported > 0 {
            estActual = reported
        } else {
            estActual = uncached * r.inputPer1M + cached * r.cacheReadPer1M + out * r.outputPer1M
        }
        let saved = max(0, cached * (r.inputPer1M - r.cacheReadPer1M))
        return (estActual, saved)
    }

    static func formatUSD(_ amount: Double, isFreeOnly: Bool = false) -> String {
        if isFreeOnly || amount <= 0.00001 { return "$0.00" }
        if amount < 0.01 { return String(format: "$%.4f", amount) }
        if amount < 10.0 { return String(format: "$%.3f", amount) }
        return String(format: "$%.2f", amount)
    }
}

/// QuotaView-inspired native Apple Charts Token, Cost, Cache Hit Rate & Activity Heatmap Dashboard.
struct UsageDashboardView: View {
    @ObservedObject var store: OrchestratorStore
    let onClose: () -> Void
    let onJumpToRoom: (UUID) -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var activeTab: UsageDashboardTab = .byModel
    @State private var timeRange: UsageTimeRange = .last7Days
    @State private var selectedModelKey: String? = nil // nil = 全部模型; non-nil = single model drill-down
    @State private var snapshot: DashboardSnapshot?
    @State private var showClearConfirm = false

    // MARK: - Filtered & Aggregated Data

    private var refreshKey: DashboardRefreshKey {
        let calendar = Calendar.current
        let byModel = activeTab == .byModel
        return DashboardRefreshKey(
            entries: store.usageEntries, tab: activeTab, range: timeRange,
            modelKey: byModel ? selectedModelKey : nil,
            agents: byModel ? store.agents : [],
            modelOptions: byModel ? DriverType.allCases.map { store.modelOptions(for: $0) } : [],
            roomTitles: byModel ? [:] : Dictionary(store.rooms.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first }),
            calendar: calendar, today: calendar.startOfDay(for: Date())
        )
    }

    private func makeSnapshot(for key: DashboardRefreshKey) -> DashboardSnapshot {
        let byModel = key.tab == .byModel
        let rangeEntries = key.range.cutoffDate(calendar: key.calendar, today: key.today).map { cutoff in
            key.entries.filter { $0.timestamp >= cutoff }
        } ?? key.entries
        let scoped = key.modelKey.map { model in rangeEntries.filter { Self.modelKey(for: $0) == model } } ?? rangeEntries
        let agents = Dictionary(key.agents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let allModels = byModel ? buildModelBuckets(from: key.entries, agents: agents) : []
        let rangeModels = !byModel ? [] : (key.range == .all ? allModels : buildModelBuckets(from: rangeEntries, agents: agents))
        let shownModels = key.modelKey.map { model in rangeModels.filter { $0.id == model } } ?? rangeModels
        let heatmapEntries = key.modelKey.map { model in key.entries.filter { Self.modelKey(for: $0) == model } } ?? key.entries

        return DashboardSnapshot(
            key: key, hasScopedEntries: !scoped.isEmpty, summary: AggregateMetrics(entries: scoped),
            allModels: allModels, shownModels: shownModels,
            timeline: byModel && !scoped.isEmpty ? makeTimelineData(entries: scoped, key: key) : nil,
            heatmap: byModel && !scoped.isEmpty ? makeHeatmap(entries: heatmapEntries, key: key) : nil,
            rooms: byModel ? [] : buildRoomBuckets(from: rangeEntries, titles: key.roomTitles)
        )
    }

    private func buildRoomBuckets(from entries: [UsageLedgerEntry], titles: [UUID: String]) -> [RoomBucket] {
        let grouped = Dictionary(grouping: entries, by: \.roomId)
        return grouped.compactMap { (roomId, list) -> RoomBucket? in
            guard let latest = list.max(by: { $0.timestamp < $1.timestamp }) else { return nil }
            return RoomBucket(
                id: roomId,
                title: titles[roomId] ?? latest.roomTitle,
                roomExists: titles[roomId] != nil,
                lastActiveAt: latest.timestamp,
                metrics: AggregateMetrics(entries: list)
            )
        }
        .sorted { $0.metrics.totalTokens > $1.metrics.totalTokens }
    }

    private static let dayFormatter = makeFormatter("M/d")
    private static let monthFormatter = makeFormatter("M月")
    private static let fullDateFormatter = makeFormatter("yyyy-MM-dd")

    private static func makeFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = format
        return formatter
    }

    /// Pre-populated full X-axis slots so even 1 single hour/day renders with crisp proportional bar width!
    private func makeTimelineData(entries: [UsageLedgerEntry], key: DashboardRefreshKey) -> UsageTimeline {
        let cal = key.calendar
        let todayStart = key.today

        if key.range == .today {
            let grouped = Dictionary(grouping: entries) { entry -> Int in
                cal.component(.hour, from: entry.timestamp)
            }
            var slots: [String] = []
            var points: [TimelineSeriesPoint] = []
            for h in 0..<24 {
                let label = String(format: "%02d", h)
                slots.append(label)
                let dt = cal.date(byAdding: .hour, value: h, to: todayStart) ?? todayStart
                let m = AggregateMetrics(entries: grouped[h] ?? [])
                points.append(TimelineSeriesPoint(date: dt, label: label, category: "缓存命中", tokens: m.cacheReadTokens))
                points.append(TimelineSeriesPoint(date: dt, label: label, category: "常规输入", tokens: m.uncachedInputTokens))
                points.append(TimelineSeriesPoint(date: dt, label: label, category: "输出与思考", tokens: m.outputTokens))
            }
            return (slots, points, 12, 3)
        }

        let startDay: Date
        if key.range == .last7Days {
            startDay = cal.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
        } else {
            let earliest = entries.map { cal.startOfDay(for: $0.timestamp) }.min() ?? todayStart
            let minSpanStart = cal.date(byAdding: .day, value: -13, to: todayStart) ?? todayStart
            let maxLookbackStart = cal.date(byAdding: .day, value: -89, to: todayStart) ?? todayStart
            startDay = max(maxLookbackStart, min(earliest, minSpanStart))
        }

        let grouped = Dictionary(grouping: entries) { entry in
            cal.startOfDay(for: entry.timestamp)
        }

        let formatter = Self.dayFormatter
        formatter.timeZone = cal.timeZone

        var slots: [String] = []
        var points: [TimelineSeriesPoint] = []
        var cursor = startDay
        var guardCount = 0
        while cursor <= todayStart && guardCount < 90 {
            let label = formatter.string(from: cursor)
            slots.append(label)
            let m = AggregateMetrics(entries: grouped[cursor] ?? [])
            points.append(TimelineSeriesPoint(date: cursor, label: label, category: "缓存命中", tokens: m.cacheReadTokens))
            points.append(TimelineSeriesPoint(date: cursor, label: label, category: "常规输入", tokens: m.uncachedInputTokens))
            points.append(TimelineSeriesPoint(date: cursor, label: label, category: "输出与思考", tokens: m.outputTokens))
            guard let next = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
            guardCount += 1
        }

        let barW: CGFloat = slots.count <= 7 ? 24 : (slots.count <= 16 ? 16 : 10)
        let strideStep = slots.count <= 10 ? 1 : (slots.count <= 20 ? 2 : max(3, slots.count / 10))
        return (slots, points, barW, strideStep)
    }

    /// 52-week (full 1-year) GitHub / QuotaView-style daily Token Activity Heatmap matrix.
    private func makeHeatmap(entries: [UsageLedgerEntry], key: DashboardRefreshKey) -> HeatmapData {
        let cal = key.calendar
        let today = key.today
        let weeksCount = 52

        // Align end of grid to the Sunday of the current week (Monday = 0 .. Sunday = 6)
        let weekdaySun1 = cal.component(.weekday, from: today) // 1=Sun, 2=Mon...7=Sat
        let monBasedIndex = (weekdaySun1 + 5) % 7 // 0=Mon ... 6=Sun
        let currentMonday = cal.date(byAdding: .day, value: -monBasedIndex, to: today) ?? today
        let firstMonday = cal.date(byAdding: .day, value: -(weeksCount - 1) * 7, to: currentMonday) ?? currentMonday

        let groupedByDay = Dictionary(grouping: entries) { entry in
            cal.startOfDay(for: entry.timestamp)
        }

        var dayTotals: [Date: AggregateMetrics] = [:]
        var maxTokens = 0
        var activeDays = 0
        for (dt, list) in groupedByDay {
            let m = AggregateMetrics(entries: list)
            dayTotals[dt] = m
            if m.totalTokens > maxTokens { maxTokens = m.totalTokens }
            if m.totalTokens > 0 && dt >= firstMonday && dt <= today { activeDays += 1 }
        }

        var columns: [[HeatmapDayCell]] = []
        var monthLabels: [(col: Int, title: String)] = []
        let monthFmt = Self.monthFormatter
        let fullFmt = Self.fullDateFormatter
        monthFmt.timeZone = cal.timeZone
        fullFmt.timeZone = cal.timeZone
        var lastMonth = -1
        var lastLabelCol = -10

        for w in 0..<weeksCount {
            guard let weekStart = cal.date(byAdding: .day, value: w * 7, to: firstMonday) else { continue }
            let mComp = cal.component(.month, from: weekStart)
            if mComp != lastMonth {
                // Skip cramped month label right next to a previous one
                if w - lastLabelCol >= 3 {
                    monthLabels.append((w, monthFmt.string(from: weekStart)))
                    lastLabelCol = w
                }
                lastMonth = mComp
            }

            var col: [HeatmapDayCell] = []
            for d in 0..<7 {
                guard let day = cal.date(byAdding: .day, value: d, to: weekStart) else { continue }
                let isFuture = day > today
                let metrics = dayTotals[day] ?? AggregateMetrics(entries: [])
                let level: Int
                if isFuture || metrics.totalTokens == 0 {
                    level = 0
                } else if maxTokens <= 0 {
                    level = 1
                } else {
                    let ratio = Double(metrics.totalTokens) / Double(maxTokens)
                    if ratio < 0.20 { level = 1 }
                    else if ratio < 0.45 { level = 2 }
                    else if ratio < 0.75 { level = 3 }
                    else { level = 4 }
                }
                col.append(HeatmapDayCell(
                    date: day,
                    dateString: fullFmt.string(from: day),
                    isFuture: isFuture,
                    level: level,
                    metrics: metrics
                ))
            }
            columns.append(col)
        }

        return HeatmapData(columns: columns, monthLabels: monthLabels, activeDays: activeDays, totalWeeks: weeksCount)
    }

    private func buildModelBuckets(from entries: [UsageLedgerEntry], agents: [String: AgentConfig]) -> [ModelBucket] {
        let grouped = Dictionary(grouping: entries) { Self.modelKey(for: $0) }
        return grouped.values.compactMap { list -> ModelBucket? in
            guard let first = list.first else { return nil }
            let m = AggregateMetrics(entries: list)
            let agent = agents[first.agentId]
            let friendlyModel = store.friendlyModelLabel(for: first.modelId, driver: first.driver)
            return ModelBucket(
                id: Self.modelKey(for: first),
                agent: agent,
                agentName: agent?.name ?? first.agentName,
                modelId: first.modelId,
                modelDisplayName: friendlyModel,
                driver: first.driver,
                isFreePool: first.isFreePool,
                metrics: m
            )
        }
        .sorted { $0.metrics.totalTokens > $1.metrics.totalTokens }
    }

    private static func modelKey(for entry: UsageLedgerEntry) -> String {
        "\(entry.agentId)|\(entry.modelId)"
    }

    // MARK: - Body

    var body: some View {
        let key = refreshKey
        return ZStack(alignment: .top) {
            GlassTheme.detailCanvasBackground(scheme)
                .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 16) {
                    if store.usageEntries.isEmpty {
                        emptyStateCard
                            .padding(.top, 56)
                    } else if let snapshot, snapshot.key.tab == key.tab,
                              snapshot.key.range == key.range, snapshot.key.modelKey == key.modelKey {
                        if activeTab == .byModel && !snapshot.allModels.isEmpty {
                            modelScopeFilterBar(snapshot.allModels)
                        }

                        if snapshot.hasScopedEntries {
                            kpiSummaryGrid(snapshot.summary)

                            if let timeline = snapshot.timeline, let heatmap = snapshot.heatmap {
                                trendChartCard(timeline, allModels: snapshot.allModels)
                                UsageActivityHeatmapCard(matrix: heatmap)
                                modelComparisonCard(snapshot.shownModels)
                            } else if activeTab == .byRoom {
                                roomRankingChartCard(snapshot.rooms)
                                roomBreakdownListCard(snapshot.rooms)
                            }
                        } else {
                            filteredEmptyBanner
                        }
                    }
                }
                .frame(maxWidth: 900)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.top, 64)
                .padding(.bottom, 28)
            }

            topUsageHUD
                .padding(.horizontal, 18)
                .padding(.top, 11)
        }
        .task(id: key) {
            snapshot = makeSnapshot(for: key)
        }
        .alert("清空全部用量记录？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                selectedModelKey = nil
                store.clearUsageLedger()
            }
        } message: {
            Text("仅清空统计账本（usage.json），不会删除你的任务群聊和工作区文件。")
        }
    }

    // MARK: - Top Floating Liquid Glass HUD

    private var topUsageHUD: some View {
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

                // Center Segmented Switch: By Model | By Room
                HStack(spacing: 3) {
                    ForEach(UsageDashboardTab.allCases) { tab in
                        let selected = activeTab == tab
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                activeTab = tab
                            }
                        } label: {
                            Text(tab.title)
                                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                                .foregroundColor(selected ? GlassTheme.textPrimary : GlassTheme.textSecondary)
                                .padding(.horizontal, 12)
                                .frame(height: 24)
                                .background(
                                    Capsule().fill(selected ? GlassTheme.sidebarRowSelectedFill(scheme) : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 4)
                .frame(height: 32)
                .liquidGlassCapsule(interactive: false)

                Spacer(minLength: 8)

                // Right: Time Range Filter Capsule
                HStack(spacing: 2) {
                    ForEach(UsageTimeRange.allCases) { range in
                        let selected = timeRange == range
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                timeRange = range
                            }
                        } label: {
                            Text(range.title)
                                .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                                .foregroundColor(selected ? GlassTheme.textPrimary : GlassTheme.textSecondary)
                                .padding(.horizontal, 9)
                                .frame(height: 24)
                                .background(
                                    Capsule().fill(selected ? GlassTheme.sidebarRowSelectedFill(scheme) : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 4)
                .frame(height: 32)
                .liquidGlassCapsule(interactive: false)

                if !store.usageEntries.isEmpty {
                    Button {
                        showClearConfirm = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(GlassTheme.textSecondary)
                            .frame(width: 32, height: 32)
                            .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .help("清空用量统计账本")
                }
            }
        }
    }

    // MARK: - Model Filter Bar (Compact Dropdown Menu Picker — Scales Cleanly to Many Models)

    private func modelScopeFilterBar(_ allModelBucketsEver: [ModelBucket]) -> some View {
        let activeBucket = selectedModelKey.flatMap { key in
            allModelBucketsEver.first(where: { $0.id == key })
        }

        return HStack(spacing: 10) {
            Text("统计范围")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(GlassTheme.textSecondary)

            Menu {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        selectedModelKey = nil
                    }
                } label: {
                    let label = "全部模型（共 \(allModelBucketsEver.count) 个）"
                    if selectedModelKey == nil {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(label)
                    }
                }

                if !allModelBucketsEver.isEmpty {
                    Divider()
                    ForEach(allModelBucketsEver) { bucket in
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                selectedModelKey = bucket.id
                            }
                        } label: {
                            let tag = bucket.isFreePool ? "免费池" : bucket.shortModelTag
                            let title = "\(bucket.agentName) · \(tag)（\(formatCompactTokens(bucket.metrics.totalTokens))）"
                            if selectedModelKey == bucket.id {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    if let bucket = activeBucket {
                        ModelBrandAvatarView(agent: bucket.agent, fallbackName: bucket.agentName, size: 16, isBusy: false)
                        Text(bucket.agentName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(GlassTheme.textPrimary)
                            .lineLimit(1)
                        Text(bucket.isFreePool ? "免费" : bucket.shortModelTag)
                            .font(.system(size: 10.5))
                            .foregroundColor(GlassTheme.textSecondary)
                            .lineLimit(1)
                    } else {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(GlassTheme.appleBlue)
                        Text("全部模型")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(GlassTheme.textPrimary)
                        Text("\(allModelBucketsEver.count)")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundColor(GlassTheme.textSecondary)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
                    }

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(GlassTheme.textTertiary)
                }
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(
                    Capsule().fill(GlassTheme.incomingBubbleFill(scheme))
                )
                .overlay(
                    Capsule().strokeBorder(GlassTheme.hairlineSubtle(scheme), lineWidth: 0.7)
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: false)
            .help("切换查看全部模型总览或单个模型的详细用量与缓存命中率")

            if activeBucket != nil {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        selectedModelKey = nil
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text("清除筛选")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(GlassTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
                }
                .buttonStyle(.plain)
            }

            Spacer()
        }
    }

    // MARK: - 4 QuotaView-Style KPI Summary Cards (Including Cache Hit Rate & Estimated Cost)

    private func kpiSummaryGrid(_ summary: AggregateMetrics) -> some View {
        let hitPct = summary.cacheHitRate * 100.0
        let cacheTint = cacheRateColor(summary.cacheHitRate)
        let allFree = summary.callCount > 0 && summary.freeCallCount == summary.callCount

        return LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12)
            ],
            spacing: 12
        ) {
            // Card 1: Total Tokens
            kpiCard(
                title: summary.unreportedCallCount > 0 ? "已报告 Token" : "总 Token 消耗",
                icon: "chart.bar.fill",
                iconColor: GlassTheme.appleBlue,
                value: formatCompactTokens(summary.totalTokens),
                footnote: "输入 \(formatCompactTokens(summary.inputTokens)) · 输出 \(formatCompactTokens(summary.outputTokens))"
            )

            // Card 2: Prompt Cache Hit Rate (with QuotaView-style circular gauge ring!)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center) {
                    Label("缓存命中率", systemImage: "bolt.circle.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    ZStack {
                        Circle()
                            .stroke(GlassTheme.subtlePillFill(scheme), lineWidth: 2.8)
                        Circle()
                            .trim(from: 0, to: CGFloat(min(1.0, max(0.0, summary.cacheHitRate))))
                            .stroke(cacheTint, style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 20, height: 20)
                }
                .frame(height: 20)

                Text(String(format: "%.1f%%", hitPct))
                    .font(.system(size: 24, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundColor(cacheTint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Text(
                    summary.savedByCacheUSD > 0.0001
                        ? "命中 \(formatCompactTokens(summary.cacheReadTokens)) · 省 \(ModelPricingEstimator.formatUSD(summary.savedByCacheUSD))"
                        : "已命中 \(formatCompactTokens(summary.cacheReadTokens)) · 减少重复输入"
                )
                .font(.system(size: 10.5))
                .foregroundColor(GlassTheme.textTertiary)
                .lineLimit(1)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 108, maxHeight: 108, alignment: .leading)
            .adaptiveChatSurface(cornerRadius: 16)

            // Card 3: Estimated Cost (Reference Pricing, $0 for Free Pool)
            kpiCard(
                title: "估算费用 (USD)",
                icon: "dollarsign.circle.fill",
                iconColor: allFree ? GlassTheme.appleGreen : GlassTheme.appleOrange,
                value: ModelPricingEstimator.formatUSD(summary.estimatedCostUSD, isFreeOnly: allFree),
                footnote: allFree
                    ? "当前全部为 OpenCode 免费池 · 零成本"
                    : (summary.savedByCacheUSD > 0.0001
                        ? "按官方参考价 · 缓存约省 \(ModelPricingEstimator.formatUSD(summary.savedByCacheUSD))"
                        : "按各模型官方公开单价估算 · 仅供参考")
            )

            // Card 4: Calls & Thinking Breakdown
            kpiCard(
                title: "调用轮次",
                icon: "arrow.triangle.2.circlepath",
                iconColor: Color(red: 0.68, green: 0.36, blue: 0.96),
                value: "\(summary.callCount)",
                footnote: summary.unreportedCallCount > 0
                    ? "其中 \(summary.unreportedCallCount) 次用量未知"
                    : summary.thinkingTokens > 0
                    ? String(format: "均耗 %.1fs · 思考 %@", summary.avgDurationSeconds, formatCompactTokens(summary.thinkingTokens))
                    : String(format: "均耗 %.1fs · 免费分担 %d 次", summary.avgDurationSeconds, summary.freeCallCount)
            )
        }
    }

    private func kpiCard(title: String, icon: String, iconColor: Color, value: String, footnote: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                Label(title, systemImage: icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(GlassTheme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Circle()
                    .fill(iconColor.opacity(0.18))
                    .frame(width: 10, height: 10)
                    .overlay(Circle().fill(iconColor).frame(width: 5, height: 5))
            }
            .frame(height: 20)

            Text(value)
                .font(.system(size: 24, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundColor(GlassTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Text(footnote)
                .font(.system(size: 10.5))
                .foregroundColor(GlassTheme.textTertiary)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 108, maxHeight: 108, alignment: .leading)
        .adaptiveChatSurface(cornerRadius: 16)
    }

    // MARK: - Chart 1: Full-Axis Proportional Token & Cache Bar Chart (Never Stretched!)

    private func trendChartCard(_ data: UsageTimeline, allModels: [ModelBucket]) -> some View {
        let selectedLabel = selectedModelKey.flatMap { key in
            allModels.first(where: { $0.id == key })?.agentName
        }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        (selectedLabel.map { "\($0) · " } ?? "")
                            + (timeRange == .today ? "今日 24 小时 Token 与缓存分布" : "每日 Token 消耗与缓存命中趋势")
                    )
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)

                    Text(timeRange == .all
                         ? "日图最多显示近 90 天 · 全年分布见下方活动点阵图"
                         : "完整时间轴按比例分布 · 绿色为前缀缓存命中，越高越省额度")
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textSecondary)
                }
                Spacer()
                chartLegendStrip
            }

            Chart(data.points) { point in
                BarMark(
                    x: .value("时段", point.label),
                    y: .value("Tokens", point.tokens),
                    width: .fixed(data.barWidth)
                )
                .foregroundStyle(by: .value("类型", point.category))
                .cornerRadius(3)
            }
            .chartXScale(domain: data.slots)
            .chartForegroundStyleScale([
                "缓存命中": GlassTheme.appleGreen,
                "常规输入": GlassTheme.appleBlue,
                "输出与思考": Color(red: 0.66, green: 0.40, blue: 0.96)
            ])
            .chartLegend(.hidden)
            .chartYAxis {
                AxisMarks(position: .leading) { val in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                        .foregroundStyle(GlassTheme.hairline(scheme))
                    if let n = val.as(Int.self) {
                        AxisValueLabel(formatCompactTokens(n))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(GlassTheme.textTertiary)
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: strideAxisValues(from: data.slots, step: data.axisStride)) { val in
                    AxisValueLabel {
                        if let s = val.as(String.self) {
                            Text(timeRange == .today ? "\(s):00" : s)
                                .font(.system(size: 9.5).monospacedDigit())
                                .foregroundStyle(GlassTheme.textSecondary)
                        }
                    }
                }
            }
            .frame(height: 178)
        }
        .padding(16)
        .adaptiveChatSurface(cornerRadius: 16)
    }

    private func strideAxisValues(from slots: [String], step: Int) -> [String] {
        guard step > 1 else { return slots }
        var out: [String] = []
        for idx in stride(from: 0, to: slots.count, by: step) {
            out.append(slots[idx])
        }
        if let last = slots.last, out.last != last, slots.count - 1 - (out.count - 1) * step >= step / 2 {
            out.append(last)
        }
        return out
    }

    // MARK: - Chart 3 & Breakdown: Per-Model Token, Cost & Cache Hit Rate

    private func modelComparisonCard(_ buckets: [ModelBucket]) -> some View {
        let topModels = Array(buckets.prefix(8))
        let maxTokens = max(1, topModels.map(\.metrics.totalTokens).max() ?? 1)

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(selectedModelKey == nil ? "各模型用量、估算费用与缓存命中率" : "单模型详细账单")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)
                    Text(selectedModelKey == nil ? "悬停左侧模型头像查看全称 · 点击任意柱条或明细行可单独透视" : "再次点击顶部「全部模型」可返回总览")
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textSecondary)
                }
                Spacer()
                Text("共 \(buckets.count) 个型号")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(GlassTheme.textTertiary)
            }

            if !topModels.isEmpty && selectedModelKey == nil {
                VStack(spacing: 14) {
                    ForEach(topModels) { bucket in
                        modelAvatarBarRow(bucket: bucket, maxTokens: maxTokens)
                    }

                    // Clean horizontal scale ticks aligned with bar track
                    HStack(spacing: 12) {
                        Color.clear.frame(width: 28, height: 1)
                        HStack {
                            Text("0")
                            Spacer()
                            Text(formatCompactTokens(maxTokens / 2))
                            Spacer()
                            Text(formatCompactTokens(maxTokens))
                        }
                        .font(.system(size: 9.5).monospacedDigit())
                        .foregroundColor(GlassTheme.textTertiary)
                        Color.clear.frame(width: 54, height: 1)
                    }
                    .padding(.top, 2)
                }
                .padding(.vertical, 6)
            }

            Divider()

            VStack(spacing: 8) {
                ForEach(buckets) { bucket in
                    modelDetailRow(bucket)
                }
            }
        }
        .padding(16)
        .adaptiveChatSurface(cornerRadius: 16)
    }

    private func modelAvatarBarRow(bucket: ModelBucket, maxTokens: Int) -> some View {
        let total = max(0, bucket.metrics.totalTokens)
        let overallRatio = min(1.0, max(0.02, Double(total) / Double(max(1, maxTokens))))
        let denom = Double(max(1, bucket.metrics.cacheReadTokens + bucket.metrics.uncachedInputTokens + bucket.metrics.outputTokens))
        let cacheShare = Double(bucket.metrics.cacheReadTokens) / denom
        let uncachedShare = Double(bucket.metrics.uncachedInputTokens) / denom
        let tooltipText = "\(bucket.agentName) · \(bucket.modelDisplayName)（总 \(formatCompactTokens(total)) · 缓存 \(String(format: "%.0f%%", bucket.metrics.cacheHitRate * 100))）"

        return Button {
            withAnimation(.easeOut(duration: 0.18)) {
                selectedModelKey = bucket.id
            }
        } label: {
            HStack(spacing: 12) {
                // Brand avatar ONLY (no crowded text label) — hover shows full model name & stats!
                ModelBrandAvatarView(
                    agent: bucket.agent,
                    fallbackName: bucket.agentName,
                    size: 28,
                    isBusy: false
                )
                .help(tooltipText)

                // Spacious proportional stacked horizontal bar
                GeometryReader { geo in
                    let trackW = max(12, geo.size.width)
                    let filledW = max(8, trackW * CGFloat(overallRatio))
                    let cacheW = filledW * CGFloat(cacheShare)
                    let uncachedW = filledW * CGFloat(uncachedShare)
                    let outW = max(0, filledW - cacheW - uncachedW)

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(GlassTheme.subtlePillFill(scheme).opacity(0.65))
                            .frame(height: 14)

                        HStack(spacing: 0) {
                            if cacheW > 0.5 {
                                Rectangle()
                                    .fill(GlassTheme.appleGreen)
                                    .frame(width: cacheW, height: 14)
                            }
                            if uncachedW > 0.5 {
                                Rectangle()
                                    .fill(GlassTheme.appleBlue)
                                    .frame(width: uncachedW, height: 14)
                            }
                            if outW > 0.5 {
                                Rectangle()
                                    .fill(Color(red: 0.66, green: 0.40, blue: 0.96))
                                    .frame(width: outW, height: 14)
                            }
                        }
                        .clipShape(Capsule())
                    }
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                .frame(height: 24)
                .help(tooltipText)

                Text(formatCompactTokens(total))
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundColor(GlassTheme.textSecondary)
                    .frame(width: 54, alignment: .trailing)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func modelDetailRow(_ bucket: ModelBucket) -> some View {
        let rate = bucket.metrics.cacheHitRate
        let tint = cacheRateColor(rate)
        let isFocused = selectedModelKey == bucket.id

        return Button {
            withAnimation(.easeOut(duration: 0.18)) {
                selectedModelKey = isFocused ? nil : bucket.id
            }
        } label: {
            HStack(spacing: 12) {
                ModelBrandAvatarView(
                    agent: bucket.agent,
                    fallbackName: bucket.agentName,
                    size: 28,
                    isBusy: false
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(bucket.agentName)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(GlassTheme.textPrimary)
                        Text(bucket.modelDisplayName)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(GlassTheme.textSecondary)
                            .lineLimit(1)
                        if bucket.isFreePool {
                            Text("免费")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundColor(GlassTheme.appleGreen)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(GlassTheme.appleGreen.opacity(0.13)))
                        }
                    }

                    Text("\(bucket.metrics.callCount) 轮 · 常规输入 \(formatCompactTokens(bucket.metrics.uncachedInputTokens)) · 缓存命中 \(formatCompactTokens(bucket.metrics.cacheReadTokens)) · 输出 \(formatCompactTokens(bucket.metrics.outputTokens))\(bucket.metrics.thinkingTokens > 0 ? "（思考 \(formatCompactTokens(bucket.metrics.thinkingTokens))）" : "")")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundColor(GlassTheme.textTertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                // Cache Hit Rate Progress Bar
                VStack(alignment: .trailing, spacing: 3) {
                    HStack(spacing: 4) {
                        Text("缓存")
                            .font(.system(size: 10))
                            .foregroundColor(GlassTheme.textTertiary)
                        Text(String(format: "%.0f%%", rate * 100))
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundColor(tint)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(GlassTheme.subtlePillFill(scheme))
                            Capsule()
                                .fill(tint)
                                .frame(width: max(rate > 0 ? 4 : 0, geo.size.width * CGFloat(rate)))
                        }
                    }
                    .frame(width: 72, height: 5)
                }

                // Estimated Cost Column
                VStack(alignment: .trailing, spacing: 1) {
                    Text(ModelPricingEstimator.formatUSD(bucket.metrics.estimatedCostUSD, isFreeOnly: bucket.isFreePool))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundColor(bucket.isFreePool ? GlassTheme.appleGreen : GlassTheme.textPrimary)
                    Text(bucket.isFreePool ? "免费池" : "估算")
                        .font(.system(size: 9.5))
                        .foregroundColor(GlassTheme.textTertiary)
                }
                .frame(width: 58, alignment: .trailing)

                VStack(alignment: .trailing, spacing: 1) {
                    Text(formatCompactTokens(bucket.metrics.totalTokens))
                        .font(.system(size: 13.5, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundColor(GlassTheme.textPrimary)
                    Text("总计")
                        .font(.system(size: 9.5))
                        .foregroundColor(GlassTheme.textTertiary)
                }
                .frame(width: 60, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isFocused ? GlassTheme.sidebarRowSelectedFill(scheme) : GlassTheme.subtlePillFill(scheme).opacity(0.55))
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - By-Room Charts & Breakdown

    private func roomRankingChartCard(_ roomBuckets: [RoomBucket]) -> some View {
        let topRooms = Array(roomBuckets.prefix(7))
        let maxTokens = max(1, topRooms.map(\.metrics.totalTokens).max() ?? 1)

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("任务群 Token 消耗排行")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)
                    Text("定位最耗 Token 的长对话 · 悬停查看明细，点击柱条可直接跳回对应任务群")
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textSecondary)
                }
                Spacer()
                chartLegendStrip
            }

            if !topRooms.isEmpty {
                VStack(spacing: 14) {
                    ForEach(topRooms) { bucket in
                        roomBarRow(bucket: bucket, maxTokens: maxTokens)
                    }

                    // Clean horizontal scale ticks aligned with bar track
                    HStack(spacing: 12) {
                        Color.clear.frame(width: 124, height: 1)
                        HStack {
                            Text("0")
                            Spacer()
                            Text(formatCompactTokens(maxTokens / 2))
                            Spacer()
                            Text(formatCompactTokens(maxTokens))
                        }
                        .font(.system(size: 9.5).monospacedDigit())
                        .foregroundColor(GlassTheme.textTertiary)
                        Color.clear.frame(width: 56, height: 1)
                    }
                    .padding(.top, 2)
                }
                .padding(.vertical, 6)
            }
        }
        .padding(16)
        .adaptiveChatSurface(cornerRadius: 16)
    }

    private func roomBarRow(bucket: RoomBucket, maxTokens: Int) -> some View {
        let total = max(0, bucket.metrics.totalTokens)
        let overallRatio = min(1.0, max(0.02, Double(total) / Double(max(1, maxTokens))))
        let denom = Double(max(1, bucket.metrics.cacheReadTokens + bucket.metrics.uncachedInputTokens + bucket.metrics.outputTokens))
        let cacheShare = Double(bucket.metrics.cacheReadTokens) / denom
        let uncachedShare = Double(bucket.metrics.uncachedInputTokens) / denom
        let tooltipText = "\(bucket.title)（总 \(formatCompactTokens(total)) · \(bucket.metrics.callCount) 轮 · 缓存 \(String(format: "%.0f%%", bucket.metrics.cacheHitRate * 100))）"

        return Button {
            if bucket.roomExists {
                onJumpToRoom(bucket.id)
            }
        } label: {
            HStack(spacing: 12) {
                Text(bucket.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(bucket.roomExists ? GlassTheme.textPrimary : GlassTheme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: 124, alignment: .leading)
                    .help(tooltipText)

                GeometryReader { geo in
                    let trackW = max(12, geo.size.width)
                    let filledW = max(8, trackW * CGFloat(overallRatio))
                    let cacheW = filledW * CGFloat(cacheShare)
                    let uncachedW = filledW * CGFloat(uncachedShare)
                    let outW = max(0, filledW - cacheW - uncachedW)

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(GlassTheme.subtlePillFill(scheme).opacity(0.65))
                            .frame(height: 12)

                        HStack(spacing: 0) {
                            if cacheW > 0.5 {
                                Rectangle()
                                    .fill(GlassTheme.appleGreen)
                                    .frame(width: cacheW, height: 12)
                            }
                            if uncachedW > 0.5 {
                                Rectangle()
                                    .fill(GlassTheme.appleBlue)
                                    .frame(width: uncachedW, height: 12)
                            }
                            if outW > 0.5 {
                                Rectangle()
                                    .fill(Color(red: 0.66, green: 0.40, blue: 0.96))
                                    .frame(width: outW, height: 12)
                            }
                        }
                        .clipShape(Capsule())
                    }
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                .frame(height: 24)
                .help(tooltipText)

                Text(formatCompactTokens(total))
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundColor(GlassTheme.textSecondary)
                    .frame(width: 56, alignment: .trailing)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!bucket.roomExists)
    }

    private func roomBreakdownListCard(_ roomBuckets: [RoomBucket]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("各对话明细（\(roomBuckets.count) 个任务群）")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)
                Spacer()
            }

            VStack(spacing: 8) {
                ForEach(roomBuckets) { bucket in
                    let rate = bucket.metrics.cacheHitRate
                    let tint = cacheRateColor(rate)

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2.5) {
                            HStack(spacing: 6) {
                                Text(bucket.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(GlassTheme.textPrimary)
                                    .lineLimit(1)
                                if !bucket.roomExists {
                                    Text("已删除")
                                        .font(.system(size: 9.5))
                                        .foregroundColor(GlassTheme.textTertiary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
                                }
                            }
                            Text("\(bucket.metrics.callCount) 轮 · 常规输入 \(formatCompactTokens(bucket.metrics.uncachedInputTokens)) · 缓存命中 \(formatCompactTokens(bucket.metrics.cacheReadTokens)) · 输出 \(formatCompactTokens(bucket.metrics.outputTokens))")
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundColor(GlassTheme.textTertiary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        VStack(alignment: .trailing, spacing: 3) {
                            Text("缓存 \(String(format: "%.0f%%", rate * 100))")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundColor(tint)
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(GlassTheme.subtlePillFill(scheme))
                                    Capsule()
                                        .fill(tint)
                                        .frame(width: max(rate > 0 ? 4 : 0, geo.size.width * CGFloat(rate)))
                                }
                            }
                            .frame(width: 68, height: 5)
                        }

                        Text(ModelPricingEstimator.formatUSD(bucket.metrics.estimatedCostUSD, isFreeOnly: bucket.metrics.freeCallCount == bucket.metrics.callCount))
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundColor(GlassTheme.textSecondary)
                            .frame(width: 54, alignment: .trailing)

                        Text(formatCompactTokens(bucket.metrics.totalTokens))
                            .font(.system(size: 13.5, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundColor(GlassTheme.textPrimary)
                            .frame(width: 58, alignment: .trailing)

                        if bucket.roomExists {
                            Button {
                                onJumpToRoom(bucket.id)
                            } label: {
                                Text("打开")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(GlassTheme.appleBlue)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(GlassTheme.appleBlue.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(GlassTheme.subtlePillFill(scheme).opacity(0.55))
                    )
                }
            }
        }
        .padding(16)
        .adaptiveChatSurface(cornerRadius: 16)
    }

    // MARK: - Empty States & Legend Helpers

    private var filteredEmptyBanner: some View {
        VStack(spacing: 10) {
            Text("该筛选条件下暂无用量记录")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(GlassTheme.textPrimary)
            Text("可以切回「全部模型」或放大右上角的时间范围查看历史数据。")
                .font(.system(size: 12))
                .foregroundColor(GlassTheme.textSecondary)
            if selectedModelKey != nil {
                Button("查看全部模型") {
                    selectedModelKey = nil
                }
                .controlSize(.small)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity)
        .adaptiveChatSurface(cornerRadius: 16)
    }

    private var emptyStateCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 32, weight: .light))
                .foregroundColor(GlassTheme.textTertiary)

            Text("暂无当前时段的用量记录")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(GlassTheme.textPrimary)

            Text("发送任意对话后，CrackCrew 会自动采集 Neon、GPT 6.2、DeepSeek 及免费池的真实 Token 消耗、估算费用与前缀缓存命中率。")
                .font(.system(size: 12.5))
                .foregroundColor(GlassTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            Button(action: onClose) {
                Text("返回群聊")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .padding(32)
        .frame(maxWidth: 520)
        .adaptiveChatSurface(cornerRadius: 18)
    }

    private var chartLegendStrip: some View {
        HStack(spacing: 10) {
            legendDot(color: GlassTheme.appleGreen, label: "缓存命中")
            legendDot(color: GlassTheme.appleBlue, label: "常规输入")
            legendDot(color: Color(red: 0.66, green: 0.40, blue: 0.96), label: "输出与思考")
        }
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6.5, height: 6.5)
            Text(label)
                .font(.system(size: 10.5))
                .foregroundColor(GlassTheme.textSecondary)
        }
    }

    private func cacheRateColor(_ rate: Double) -> Color {
        if rate >= 0.45 { return GlassTheme.appleGreen }
        if rate >= 0.15 { return GlassTheme.appleBlue }
        return GlassTheme.appleOrange
    }

    static func formatCompactTokens(_ n: Int) -> String {
        if n >= 1_000_000 {
            return String(format: "%.2fM", Double(n) / 1_000_000.0)
        }
        if n >= 1_000 {
            return String(format: "%.1fK", Double(n) / 1_000.0)
        }
        return "\(n)"
    }

    private func formatCompactTokens(_ n: Int) -> String {
        Self.formatCompactTokens(n)
    }
}

// MARK: - Full-Year Activity Heatmap

private struct UsageActivityHeatmapCard: View {
    let matrix: HeatmapData

    @Environment(\.colorScheme) private var scheme
    @State private var hoveredDay: Date?

    var body: some View {
        let hovered = hoveredDay.flatMap { date in
            matrix.columns.lazy.joined().first { $0.date == date && !$0.isFuture }
        }
        return VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("全年 Token 活动点阵图（近 \(matrix.totalWeeks) 周）")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)
                    if let hovered {
                        Text("\(hovered.dateString) · 消耗 \(UsageDashboardView.formatCompactTokens(hovered.metrics.totalTokens))（\(hovered.metrics.callCount) 轮 · 缓存 \(String(format: "%.0f%%", hovered.metrics.cacheHitRate * 100)) · 估 \(ModelPricingEstimator.formatUSD(hovered.metrics.estimatedCostUSD))）")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundColor(GlassTheme.appleBlue)
                    } else {
                        Text("过去一年活跃 \(matrix.activeDays) 天 · 悬停任意方格查看当日精确 Token、缓存率与估算费用")
                            .font(.system(size: 11))
                            .foregroundColor(GlassTheme.textSecondary)
                    }
                }

                Spacer()

                // Intensity Legend: 少 □□□□□ 多
                HStack(spacing: 4) {
                    Text("少")
                        .font(.system(size: 10))
                        .foregroundColor(GlassTheme.textTertiary)
                    ForEach(0...4, id: \.self) { lvl in
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(heatmapCellColor(level: lvl, isFuture: false))
                            .frame(width: 10, height: 10)
                    }
                    Text("多")
                        .font(.system(size: 10))
                        .foregroundColor(GlassTheme.textTertiary)
                }
            }

            // Full-width adaptive 52-week matrix (fills 100% of card width with zero awkward right void!)
            GeometryReader { geo in
                let weekCols = max(1, matrix.columns.count)
                let axisW: CGFloat = 18
                let axisGap: CGFloat = 6
                let cellGap: CGFloat = 3.0
                let usableW = max(200, geo.size.width - axisW - axisGap)
                let cellSize = max(7.0, min(14.0, (usableW - CGFloat(weekCols - 1) * cellGap) / CGFloat(weekCols)))
                let cornerR = max(2.0, cellSize * 0.24)
                let gridW = CGFloat(weekCols) * cellSize + CGFloat(weekCols - 1) * cellGap

                VStack(alignment: .leading, spacing: 5) {
                    // Month headers aligned cleanly above their week columns
                    ZStack(alignment: .leading) {
                        Color.clear.frame(width: axisW + axisGap + gridW, height: 13)
                        ForEach(matrix.monthLabels, id: \.col) { item in
                            Text(item.title)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundColor(GlassTheme.textTertiary)
                                .offset(x: axisW + axisGap + CGFloat(item.col) * (cellSize + cellGap))
                        }
                    }

                    HStack(alignment: .top, spacing: axisGap) {
                        // Weekday axis (一 / 三 / 五 / 日)
                        VStack(alignment: .trailing, spacing: cellGap) {
                            ForEach(0..<7, id: \.self) { row in
                                let lbl = row == 0 ? "一" : (row == 2 ? "三" : (row == 4 ? "五" : (row == 6 ? "日" : "")))
                                Text(lbl)
                                    .font(.system(size: 9))
                                    .foregroundColor(GlassTheme.textTertiary)
                                    .frame(width: axisW, height: cellSize, alignment: .trailing)
                            }
                        }

                        // 52 Week columns × 7 days filling the entire horizontal width seamlessly
                        HStack(spacing: cellGap) {
                            ForEach(matrix.columns.indices, id: \.self) { colIdx in
                                VStack(spacing: cellGap) {
                                    ForEach(matrix.columns[colIdx]) { cell in
                                        let isHovered = hoveredDay == cell.id
                                        RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                                            .fill(heatmapCellColor(level: cell.level, isFuture: cell.isFuture))
                                            .frame(width: cellSize, height: cellSize)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                                                    .strokeBorder(
                                                        isHovered ? GlassTheme.textPrimary.opacity(0.65) : Color.clear,
                                                        lineWidth: 1.0
                                                    )
                                            )
                                            .onHover { inside in
                                                if inside && !cell.isFuture {
                                                    hoveredDay = cell.id
                                                } else if !inside && hoveredDay == cell.id {
                                                    hoveredDay = nil
                                                }
                                            }
                                            .help(cell.isFuture ? "" : "\(cell.dateString)：\(UsageDashboardView.formatCompactTokens(cell.metrics.totalTokens)) tokens")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .frame(height: 122)
        }
        .padding(16)
        .adaptiveChatSurface(cornerRadius: 16)
    }

    private func heatmapCellColor(level: Int, isFuture: Bool) -> Color {
        if isFuture {
            return scheme == .dark ? Color(white: 1.0, opacity: 0.025) : Color(white: 0.0, opacity: 0.025)
        }
        switch level {
        case 0:
            return scheme == .dark ? Color(white: 1.0, opacity: 0.07) : Color(white: 0.0, opacity: 0.06)
        case 1:
            return GlassTheme.appleGreen.opacity(scheme == .dark ? 0.30 : 0.28)
        case 2:
            return GlassTheme.appleGreen.opacity(scheme == .dark ? 0.52 : 0.50)
        case 3:
            return GlassTheme.appleGreen.opacity(scheme == .dark ? 0.76 : 0.74)
        default:
            return GlassTheme.appleGreen
        }
    }
}

// MARK: - Helper Analytics Structs

private typealias UsageTimeline = (slots: [String], points: [TimelineSeriesPoint], barWidth: CGFloat, axisStride: Int)

private struct DashboardRefreshKey: Equatable {
    let entries: [UsageLedgerEntry]
    let tab: UsageDashboardTab
    let range: UsageTimeRange
    let modelKey: String?
    let agents: [AgentConfig]
    let modelOptions: [[ModelOption]]
    let roomTitles: [UUID: String]
    let calendar: Calendar
    let today: Date
}

private struct DashboardSnapshot {
    let key: DashboardRefreshKey
    let hasScopedEntries: Bool
    let summary: AggregateMetrics
    let allModels: [ModelBucket]
    let shownModels: [ModelBucket]
    let timeline: UsageTimeline?
    let heatmap: HeatmapData?
    let rooms: [RoomBucket]
}

private struct AggregateMetrics {
    var totalTokens: Int = 0
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var thinkingTokens: Int = 0
    var cacheReadTokens: Int = 0
    var uncachedInputTokens: Int = 0
    var callCount: Int = 0
    var unreportedCallCount: Int = 0
    var freeCallCount: Int = 0
    var avgDurationSeconds: Double = 0
    var estimatedCostUSD: Double = 0
    var savedByCacheUSD: Double = 0

    var cacheHitRate: Double {
        guard inputTokens > 0 else { return 0 }
        return min(1.0, max(0.0, Double(cacheReadTokens) / Double(inputTokens)))
    }

    init(entries: [UsageLedgerEntry]) {
        self.callCount = entries.count
        var durSum: Double = 0
        for e in entries {
            if e.usageReported == false { unreportedCallCount += 1 }
            totalTokens += e.usage.effectiveTotalTokens
            inputTokens += e.usage.inputTokens
            outputTokens += e.usage.outputTokens
            thinkingTokens += e.usage.thinkingTokens
            cacheReadTokens += e.usage.cacheReadTokens
            uncachedInputTokens += e.usage.uncachedInputTokens
            durSum += e.durationSeconds
            if e.isFreePool { freeCallCount += 1 }
            let cost = ModelPricingEstimator.estimateCostUSD(for: e)
            estimatedCostUSD += cost.actualUSD
            savedByCacheUSD += cost.savedByCacheUSD
        }
        self.avgDurationSeconds = entries.isEmpty ? 0 : (durSum / Double(entries.count))
    }
}

private struct ModelBucket: Identifiable {
    let id: String
    let agent: AgentConfig?
    let agentName: String
    let modelId: String
    let modelDisplayName: String
    let driver: DriverType
    let isFreePool: Bool
    let metrics: AggregateMetrics

    var shortModelTag: String {
        let base = modelDisplayName.replacingOccurrences(of: " (opencode)", with: "")
        return base.count > 14 ? String(base.prefix(13)) + "…" : base
    }

    var chartLabel: String {
        let short = modelDisplayName.count > 16 ? String(modelDisplayName.prefix(15)) + "…" : modelDisplayName
        return agentName == short ? agentName : "\(agentName) · \(short)"
    }
}

private struct RoomBucket: Identifiable {
    let id: UUID
    let title: String
    let roomExists: Bool
    let lastActiveAt: Date
    let metrics: AggregateMetrics
}

private struct TimelineSeriesPoint: Identifiable {
    let id = UUID()
    let date: Date
    let label: String
    let category: String
    let tokens: Int
}

private struct ModelBarPoint: Identifiable {
    let id = UUID()
    let name: String
    let category: String
    let tokens: Int
}

private struct HeatmapDayCell: Identifiable, Equatable {
    var id: Date { date }
    let date: Date
    let dateString: String
    let isFuture: Bool
    let level: Int
    let metrics: AggregateMetrics

    static func == (lhs: HeatmapDayCell, rhs: HeatmapDayCell) -> Bool {
        lhs.date == rhs.date && lhs.level == rhs.level
    }
}

private struct HeatmapData {
    let columns: [[HeatmapDayCell]]
    let monthLabels: [(col: Int, title: String)]
    let activeDays: Int
    let totalWeeks: Int
}
