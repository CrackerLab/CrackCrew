import SwiftUI
import GlassCrewCore

struct LiveMessageBubble: View {
    @ObservedObject var live: LiveChatMessage
    let agent: AgentConfig?
    let isOrchestrator: Bool
    var canvasWidth: CGFloat = 900
    let onOpenFile: (FileCardItem) -> Void
    let onVisibleOutput: () -> Void

    var body: some View {
        MessageBubbleView(
            message: live.message,
            agent: agent,
            isOrchestrator: isOrchestrator,
            canvasWidth: canvasWidth,
            onOpenFile: onOpenFile,
            liveState: live
        )
        .onReceive(live.$message.dropFirst()) { _ in onVisibleOutput() }
    }
}

struct MessageBubbleView: View {
    let message: ChatMessage
    let agent: AgentConfig?
    let isOrchestrator: Bool
    var canvasWidth: CGFloat = 900
    let onOpenFile: (FileCardItem) -> Void
    var liveState: LiveChatMessage? = nil

    @Environment(\.colorScheme) private var scheme
    @State private var showActivities = false
    @State private var userToggledThinking: Bool? = nil
    @State private var isHovered = false

    private var aiBubbleMaxWidth: CGFloat {
        min(820, max(360, (canvasWidth - 88) * 0.76))
    }

    private var userBubbleMaxWidth: CGFloat {
        min(620, max(280, (canvasWidth - 88) * 0.62))
    }

    private var accentColor: Color {
        if message.isError { return GlassTheme.appleRed }
        if message.senderType == .watchdog { return GlassTheme.appleOrange }
        return agent?.accent.color ?? GlassTheme.appleBlue
    }

    private var agentHeaderTooltip: String {
        let name = agent?.name ?? message.senderName
        let driverLabel = agent?.driver.displayName ?? ""
        var parts: [String] = [name]
        if let actual = message.resolvedModel, !actual.isEmpty {
            parts.append("实际模型：\(actual)")
        }
        if let effort = message.resolvedReasoningEffort, !effort.isEmpty {
            parts.append("思考深度：\(effort)")
        }
        if let u = message.usage, u.hasData {
            let pct = Int(round(u.cacheHitRate * 100))
            parts.append("Token：\(UsageDashboardView.formatCompactTokens(u.effectiveTotalTokens))（缓存命中 \(pct)%）")
        }
        if !driverLabel.isEmpty {
            parts.append(driverLabel)
        }
        return parts.joined(separator: " · ")
    }

    private var hoverModelBadgeText: String? {
        guard let actualModel = message.resolvedModel, !actualModel.isEmpty else { return nil }
        let base = ModelCatalogService.shared.friendlyLabel(for: actualModel, driver: agent?.driver)
        if let effort = message.resolvedReasoningEffort, !effort.isEmpty {
            let badge = ModelCatalogService.effortShortBadge(effort)
            if !base.lowercased().contains("(\(effort.lowercased()))") {
                return "\(base) · \(badge)"
            }
        }
        return base
    }

    private var visibleActivities: [ToolActivity] {
        if message.isStreaming {
            return message.activities
        }
        let placeholders: Set<String> = ["正在思考...", "正在思考…", "思考中...", "已接单，开始处理..."]
        return message.activities.filter { !placeholders.contains($0.label.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    var body: some View {
        Group {
            switch message.senderType {
            case .user:
                userRow
            case .system:
                systemRow
            case .watchdog:
                watchdogRow
            case .agent:
                agentRow
            }
        }
        .onHover { isHovered = $0 }
    }

    // MARK: - User Bubble (Authentic Apple Messages Blue in Both Light & Dark)

    private var userRow: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
                Text(message.content)
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundColor(.white)
                    .textSelection(.enabled)
                    .lineSpacing(3)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(shape.fill(GlassTheme.userBubbleBlue(scheme)))
                    .frame(maxWidth: userBubbleMaxWidth, alignment: .trailing)

                Text(formatTime(message.timestamp))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundColor(GlassTheme.textTertiary)
                    .padding(.trailing, 6)
                    .opacity(isHovered ? 1.0 : 0.0)
                    .animation(.easeOut(duration: 0.16), value: isHovered)
            }
        }
    }

    // MARK: - Quiet System Notice

    private var systemRow: some View {
        VStack(spacing: 8) {
            if message.fileCards.isEmpty {
                Text(message.content)
                    .font(.system(size: 11.5))
                    .foregroundColor(GlassTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(GlassTheme.subtlePillFill(scheme))
                            .overlay(Capsule().strokeBorder(GlassTheme.hairlineSubtle(scheme), lineWidth: 0.5))
                    )
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "paperclip")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(GlassTheme.textSecondary)
                        Text(message.content)
                            .font(.system(size: 12))
                            .foregroundColor(GlassTheme.textSecondary)
                            .textSelection(.enabled)
                    }
                    fileCardsStrip
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .frame(maxWidth: 620, alignment: .leading)
                .adaptiveChatSurface(cornerRadius: 14)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Watchdog Checkup Card

    private var watchdogRow: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(GlassTheme.subtlePillFill(scheme))
                    .frame(width: 26, height: 26)
                    .overlay(Circle().strokeBorder(GlassTheme.hairline(scheme), lineWidth: 0.5))
                Circle()
                    .fill(GlassTheme.appleOrange)
                    .frame(width: 7, height: 7)
            }
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(message.senderName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)

                    Text("巡检")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(GlassTheme.appleOrange)

                    Spacer()

                    Text(formatTime(message.timestamp))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundColor(GlassTheme.textTertiary)
                }

                messageMarkdown
                    .font(.system(size: 13))
                    .foregroundColor(GlassTheme.textPrimary)
                    .textSelection(.enabled)
                    .lineSpacing(3.5)
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 11)
            .frame(maxWidth: aiBubbleMaxWidth, alignment: .leading)
            .adaptiveChatSurface(cornerRadius: 16)

            Spacer(minLength: 40)
        }
    }

    // MARK: - AI Colleague Bubble (Crisp Adaptive Apple Messages Surface)

    private var agentRow: some View {
        HStack(alignment: .top, spacing: 10) {
            // Model brand emblem avatar (falls back cleanly to crisp initial letter for unknown models)
            ModelBrandAvatarView(
                agent: agent,
                fallbackName: message.senderName,
                size: 28,
                isBusy: message.isStreaming
            )
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Text(message.senderName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)

                    if message.isError {
                        Text("执行出错")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(GlassTheme.errorTextColor(scheme))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(GlassTheme.appleRed.opacity(scheme == .dark ? 0.16 : 0.11))
                            )
                    } else if isOrchestrator {
                        Text("总控")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(GlassTheme.textTertiary)
                    }

                    if message.isStreaming {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.72)

                        liveTelemetryLabel
                    } else if let dur = message.durationSeconds {
                        Text(String(format: "%.1fs", dur))
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundColor(GlassTheme.textTertiary)
                            .opacity(isHovered ? 1.0 : 0.72)
                    }

                    if let badgeText = hoverModelBadgeText {
                        Text(badgeText)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(GlassTheme.textTertiary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
                            .opacity(isHovered || message.isStreaming ? 0.95 : 0.0)
                            .animation(.easeOut(duration: 0.16), value: isHovered)
                    }

                    Spacer()

                    Text(formatTime(message.timestamp))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundColor(GlassTheme.textTertiary)
                        .opacity(isHovered ? 1.0 : 0.55)
                }
                .help(agentHeaderTooltip)

                if !visibleActivities.isEmpty {
                    activityMicroPill
                }

                if let thinking = message.thinkingContent?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !thinking.isEmpty {
                    thinkingChainPanel(thinking)
                }

                if !message.content.isEmpty {
                    messageMarkdown
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundColor(
                            message.isError
                                ? GlassTheme.errorTextColor(scheme)
                                : GlassTheme.textPrimary
                        )
                        .textSelection(.enabled)
                        .lineSpacing(4)
                } else if message.isStreaming && (message.thinkingContent?.isEmpty ?? true) {
                    Text(visibleActivities.isEmpty ? "正在思考…" : "正在执行工具并整理结果…")
                        .font(.system(size: 13))
                        .foregroundColor(GlassTheme.textTertiary)
                }

                if !message.fileCards.isEmpty {
                    fileCardsStrip
                }

                if let target = message.relayTarget {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.system(size: 10, weight: .medium))
                        Text("已转交 @\(target) 继续处理")
                            .font(.system(size: 11.5))
                    }
                    .foregroundColor(GlassTheme.textSecondary)
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .frame(maxWidth: aiBubbleMaxWidth, alignment: .leading)
            .adaptiveChatSurface(cornerRadius: 18, isError: message.isError)

            Spacer(minLength: 44)
        }
    }

    // MARK: - Unified Live Streaming Telemetry (Elapsed Timer + Stage + Token/s Rate)

    private var liveTelemetryLabel: some View {
        let startedAt = liveState?.startedAt ?? message.timestamp
        return TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let now = context.date
            let elapsed = max(0, Int(now.timeIntervalSince(startedAt)))
            let lastEvent = liveState?.lastEventAt ?? startedAt
            let idle = max(0, Int(now.timeIntervalSince(lastEvent)))
            let hasThinking = !(message.thinkingContent ?? "").isEmpty

            let phase: String = {
                if !message.content.isEmpty { return "输出中" }
                if hasThinking { return "思考中" }
                if !visibleActivities.isEmpty { return "工具处理中" }
                if idle >= 20 { return "深度思考（等待响应）" }
                return "思考中"
            }()

            let ratePart: String = {
                if let rate = liveState?.estimatedTokensPerSecond(at: now), rate >= 1 {
                    return " · ~\(Int(round(rate))) tok/s"
                }
                return ""
            }()

            let thinkTokPart: String = {
                if let tk = liveState?.liveThinkingTokens, tk > 0 {
                    return " · 思考 \(UsageDashboardView.formatCompactTokens(tk))"
                }
                return ""
            }()

            Text("\(phase) \(elapsed)s\(ratePart)\(thinkTokPart)")
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundColor(idle >= 20 && message.content.isEmpty && !hasThinking ? GlassTheme.appleOrange : GlassTheme.textSecondary)
                .lineLimit(1)
        }
    }

    // MARK: - Collapsible Thinking Chain Panel (Unified Across OpenCode / Codex / OpenAI API / agy)

    private func thinkingChainPanel(_ thinking: String) -> some View {
        let isActivelyThinking = message.isStreaming && message.content.isEmpty
        let isExpanded = userToggledThinking ?? isActivelyThinking

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                    userToggledThinking = !isExpanded
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textTertiary)
                    Image(systemName: "brain")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(isActivelyThinking ? GlassTheme.appleBlue : GlassTheme.textTertiary)
                    Text(isActivelyThinking ? "正在思考（\(thinking.count) 字）" : "思考过程（\(thinking.count) 字）")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(GlassTheme.subtlePillFill(scheme))
                        .overlay(Capsule().strokeBorder(GlassTheme.hairlineSubtle(scheme), lineWidth: 0.5))
                )
            }
            .buttonStyle(.plain)

            if isExpanded {
                ScrollView(.vertical, showsIndicators: true) {
                    Text(thinking)
                        .font(.system(size: 11.5))
                        .foregroundColor(GlassTheme.textSecondary)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 148)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(GlassTheme.subtlePillFill(scheme).opacity(0.65))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(GlassTheme.hairlineSubtle(scheme), lineWidth: 0.5)
                        )
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    // MARK: - Whisper-Quiet Activity Micro-Pill

    private var activityMicroPill: some View {
        let items = visibleActivities
        let summaryLabel: String = {
            if message.isStreaming {
                return items.last?.label ?? "处理中…"
            }
            if items.count == 1, let only = items.first {
                return only.label
            }
            return "已执行 \(items.count) 项操作"
        }()

        return VStack(alignment: .leading, spacing: 5) {
            Button {
                withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                    showActivities.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: showActivities ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textTertiary)
                    Text(summaryLabel)
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(GlassTheme.subtlePillFill(scheme))
                        .overlay(Capsule().strokeBorder(GlassTheme.hairlineSubtle(scheme), lineWidth: 0.5))
                )
            }
            .buttonStyle(.plain)

            if showActivities {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(items) { act in
                        HStack(spacing: 7) {
                            Circle()
                                .fill(GlassTheme.textTertiary)
                                .frame(width: 3.5, height: 3.5)
                            Text(act.label)
                                .font(.system(size: 11))
                                .foregroundColor(GlassTheme.textSecondary)
                        }
                    }
                }
                .padding(.leading, 10)
                .padding(.vertical, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    // MARK: - Finder-Like Liquid Glass File Cards

    private var fileCardsStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(message.fileCards) { card in
                FinderFileCardRow(card: card, iconName: iconForFile(card.fileName), sizeLabel: formatBytes(card.sizeBytes)) {
                    onOpenFile(card)
                }
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Formatting Helpers

    @ViewBuilder private var messageMarkdown: some View {
        if message.content.utf8.count <= 4_096 {
            Text(markdownAttributed(message.content))
        } else {
            LongMessageMarkdown(content: message.content, isStreaming: message.isStreaming)
        }
    }

    private final class FormattedMessage {
        let text: AttributedString
        init(_ text: AttributedString) { self.text = text }
    }

    private static let formattedMessages: NSCache<NSString, FormattedMessage> = {
        let cache = NSCache<NSString, FormattedMessage>()
        cache.countLimit = 160
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    private func markdownAttributed(_ text: String) -> AttributedString {
        let key = text as NSString
        if !message.isStreaming, let cached = Self.formattedMessages.object(forKey: key) { return cached.text }
        let formatted = (try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
        if !message.isStreaming {
            Self.formattedMessages.setObject(FormattedMessage(formatted), forKey: key, cost: text.utf8.count * 3)
        }
        return formatted
    }

    private func formatTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    private func iconForFile(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "md", "txt", "rtf": return "doc.text"
        case "pdf": return "doc.richtext"
        case "png", "jpg", "jpeg", "webp", "svg": return "photo"
        case "csv", "xlsx", "xls": return "tablecells"
        case "swift", "py", "ts", "js", "json", "html", "css": return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }
}

private struct LongMessageMarkdown: View {
    let content: String
    let isStreaming: Bool
    @State private var formatted: (source: String, rendered: AttributedString)?

    private struct RenderingRequest: Equatable {
        let complete: String?
        let streamedBucket: Int
    }

    private var request: RenderingRequest {
        RenderingRequest(complete: isStreaming ? nil : content,
                         streamedBucket: isStreaming ? content.utf8.count / 8_192 : 0)
    }

    var body: some View {
        Text(displayedText)
            .task(id: request) {
                let source: String
                if let complete = request.complete {
                    source = complete
                } else if let boundary = content.range(of: "\n\n", options: .backwards)?.upperBound {
                    source = String(content[..<boundary])
                    guard source != formatted?.source else { return }
                } else {
                    return
                }
                let prefix = isStreaming && formatted.map({ source.hasPrefix($0.source) }) == true ? formatted : nil
                let unformatted = prefix.map { String(source.dropFirst($0.source.count)) } ?? source
                let work = Task.detached(priority: .utility) {
                    guard !Task.isCancelled else { return AttributedString() }
                    return (try? AttributedString(
                        markdown: unformatted, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
                    )) ?? AttributedString(unformatted)
                }
                let rendered = await withTaskCancellationHandler {
                    await work.value
                } onCancel: {
                    work.cancel()
                }
                guard !Task.isCancelled else { return }
                var preview = prefix?.rendered ?? AttributedString()
                preview.append(rendered)
                formatted = (source, preview)
            }
    }

    private var displayedText: AttributedString {
        guard let formatted else { return AttributedString(content) }
        if content == formatted.source { return formatted.rendered }
        guard isStreaming, content.hasPrefix(formatted.source),
              let end = content.utf8.index(content.utf8.startIndex,
                                           offsetBy: formatted.source.utf8.count,
                                           limitedBy: content.utf8.endIndex).flatMap({ String.Index($0, within: content) })
        else { return AttributedString(content) }
        var text = formatted.rendered
        text.append(AttributedString(content[end...]))
        return text
    }
}

private struct FinderFileCardRow: View {
    let card: FileCardItem
    let iconName: String
    let sizeLabel: String
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                Image(systemName: iconName)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundColor(GlassTheme.textPrimary)
                    .frame(width: 30, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(GlassTheme.subtlePillFill(scheme))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(GlassTheme.hairlineSubtle(scheme), lineWidth: 0.5)
                            )
                    )

                VStack(alignment: .leading, spacing: 1) {
                    Text(card.fileName)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(GlassTheme.textPrimary)
                        .lineLimit(1)
                    Text(sizeLabel)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundColor(GlassTheme.textTertiary)
                }

                Spacer()

                Image(systemName: "arrow.up.forward")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(hovered ? GlassTheme.textPrimary : GlassTheme.textTertiary)
                    .padding(.trailing, 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .liquidGlassCard(cornerRadius: 12, interactive: true)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("点击打开 \(card.fileName)")
    }
}
