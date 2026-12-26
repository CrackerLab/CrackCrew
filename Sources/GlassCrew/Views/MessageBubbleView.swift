import Combine
import SwiftUI
import GlassCrewCore

/// Keep the mounted bubble and its measured height while its reader is away.
/// Only the subscription used for painting is paused. The store keeps receiving
/// all text, progress, cancellations and terminal events.
@MainActor
private final class LivePaint: ObservableObject {
    private var observation: AnyCancellable?

    private weak var current: LiveChatMessage?
    private var mounted = false
    private var detached = false

    func appear(_ source: LiveChatMessage?) -> Bool {
        mounted = true
        follow(source)
        guard detached else { return false }
        detached = false
        // A reused lazy row can still be showing the old snapshot during
        // onAppear. Invalidate it after its observation has been reattached.
        Task { @MainActor [weak self] in
            guard let self, mounted else { return }
            objectWillChange.send()
        }
        return true
    }

    func disappear() {
        mounted = false
        detached = true
        follow(nil)
    }

    func follow(_ source: LiveChatMessage?) {
        guard mounted || source == nil, current !== source else { return }
        current = source
        // State already arrives in 33 ms batches. Defer only the view update
        // so a key press or scroll need not render a just-arrived token first.
        // The store, the typing state and terminal events keep their timing.
        observation = source?.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak source] in
                guard let self, let source, current === source, mounted else { return }
                objectWillChange.send()
            }
    }
}

struct LiveMessageBubble: View {
    let live: LiveChatMessage
    @StateObject private var paint = LivePaint()
    @Environment(\.followingReply) private var following
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var paused = false
    @State private var wasVisible = false
    private enum Exposure: Equatable { case visible, nearby, below }

    let agent: AgentConfig?
    let isOrchestrator: Bool
    var canvasWidth: CGFloat = 900
    let onOpenFile: (FileCardItem) -> Void
    let onRevealFile: (FileCardItem) -> Void
    var playback: ReplyPlayback? = nil

    var body: some View {
        // A progress-only event may be the last one before the final reply.
        // Only stop repainting the body after text has actually started.
        let holdText = !live.message.content.isEmpty && paused && !following && !voiceOver
        MessageBubbleView(
            message: live.message.displayDraft,
            agent: agent,
            isOrchestrator: isOrchestrator,
            canvasWidth: canvasWidth,
            onOpenFile: onOpenFile,
            onRevealFile: onRevealFile,
            liveState: live, playback: playback, suspendClock: holdText
        )
        .onGeometryChange(for: Exposure.self) { geometry in
            guard let viewport = geometry.bounds(of: .scrollView), viewport.height > 0 else { return .nearby }
            // Keep a margin for the return gesture. Suspending only below the
            // viewport avoids changing the reader's vertical offset.
            if viewport.maxY < -160 { return .below }
            if viewport.maxY > 0 && viewport.minY < geometry.size.height { return .visible }
            return .nearby
        } action: { position in
            if position == .visible, !wasVisible { wasVisible = true }
            let hold = wasVisible && position == .below
            if hold != paused { paused = hold }
        }
        // LazyVStack can retain the view's state without delivering a final
        // geometry change. Stop this window's subscription at disappearance.
        .onAppear {
            if paint.appear(holdText ? nil : live) {
                playback?.finish(live.message.displayDraft.content)
            }
        }
        .onDisappear { paint.disappear() }
        .onChange(of: holdText ? nil : ObjectIdentifier(live), initial: true) { before, visibleID in
            if before != visibleID {
                // Do not animate a backlog the reader missed. Future replies
                // and newly received text retain their normal pacing.
                playback?.finish(live.message.displayDraft.content)
            }
            paint.follow(visibleID == nil ? nil : live)
        }
        .onChange(of: live.message.content.isEmpty) { _, cleared in
            if cleared { playback?.finish("") }
        }
    }
}

struct MessageBubbleView: View, Equatable {
    let message: ChatMessage
    let agent: AgentConfig?
    let isOrchestrator: Bool
    var canvasWidth: CGFloat = 900
    let onOpenFile: (FileCardItem) -> Void
    let onRevealFile: (FileCardItem) -> Void
    var liveState: LiveChatMessage? = nil
    var playback: ReplyPlayback? = nil
    var suspendClock = false
    var decisionStore: OrchestratorStore? = nil
    var decisionRoomID: UUID? = nil
    var decisionDraft: DecisionDraft? = nil

    @Environment(\.colorScheme) private var scheme

    nonisolated static func clampedAIBubbleMaxWidth(_ canvasWidth: CGFloat) -> CGFloat {
        min(820, max(360, (canvasWidth - 88) * 0.76))
    }

    nonisolated static func clampedUserBubbleMaxWidth(_ canvasWidth: CGFloat) -> CGFloat {
        min(620, max(280, (canvasWidth - 88) * 0.62))
    }

    nonisolated static func == (lhs: MessageBubbleView, rhs: MessageBubbleView) -> Bool {
        guard !lhs.message.isStreaming, !rhs.message.isStreaming else { return false }
        return lhs.message == rhs.message
            && lhs.decisionDraft === rhs.decisionDraft
            && lhs.decisionStore === rhs.decisionStore && lhs.decisionRoomID == rhs.decisionRoomID
            && lhs.playback === rhs.playback
            && lhs.agent == rhs.agent
            && lhs.isOrchestrator == rhs.isOrchestrator
            && Int(Self.clampedAIBubbleMaxWidth(lhs.canvasWidth).rounded()) == Int(Self.clampedAIBubbleMaxWidth(rhs.canvasWidth).rounded())
            && Int(Self.clampedUserBubbleMaxWidth(lhs.canvasWidth).rounded()) == Int(Self.clampedUserBubbleMaxWidth(rhs.canvasWidth).rounded())
    }

    private var aiBubbleMaxWidth: CGFloat {
        Self.clampedAIBubbleMaxWidth(canvasWidth)
    }

    private var userBubbleMaxWidth: CGFloat {
        Self.clampedUserBubbleMaxWidth(canvasWidth)
    }

    private var accentColor: Color {
        if message.isError { return GlassTheme.appleRed }
        if message.senderType == .watchdog { return GlassTheme.appleOrange }
        return agent?.accent.color ?? GlassTheme.appleBlue
    }

    private var modelBadgeText: String? {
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

    private static let activityPlaceholders: Set<String> = ["正在思考...", "正在思考…", "思考中...", "已接单，开始处理..."]

    static func filteredActivities(for message: ChatMessage) -> [ToolActivity] {
        if message.isStreaming {
            return message.activities
        }
        return message.activities.filter { !activityPlaceholders.contains($0.label.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private var visibleActivities: [ToolActivity] {
        Self.filteredActivities(for: message)
    }

    var body: some View {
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

    // MARK: - User Bubble (Authentic Apple Messages Blue in Both Light & Dark)

    private var userRow: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
                Group {
                    if MessageGlyphs.requiresShaping(message.content) {
                        LongMessageText(value: AttributedString(message.content),
                                        typography: MessageTypography(color: .white), lineSpacing: 3)
                    } else {
                        Text(message.content)
                    }
                }
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundColor(.white)
                    .textSelection(.enabled)
                    .lineSpacing(3)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(shape.fill(GlassTheme.userBubbleBlue(scheme)))
                    .frame(maxWidth: userBubbleMaxWidth, alignment: .trailing)

                if let summary = message.deliverySummary {
                    Text(summary)
                        .font(.caption)
                        .foregroundColor(message.isError ? GlassTheme.errorTextColor(scheme) : GlassTheme.detailText(scheme))
                        .frame(maxWidth: userBubbleMaxWidth, alignment: .trailing)
                        .fixedSize(horizontal: false, vertical: true)
                } else if message.awaitingDispatch == true {
                    Label("等待发送", systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if message.isError {
                    Label("未确认发送，已从后续上下文排除", systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundColor(GlassTheme.appleRed)
                }
                HStack(spacing: 9) {
                    if message.mayRecoverText, let decisionStore, let decisionRoomID {
                        RecoverTextButton(store: decisionStore, roomID: decisionRoomID, messageID: message.id)
                    }
                    Text(formatTime(message.timestamp))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundColor(GlassTheme.textSecondary)
                }
                .padding(.trailing, 6)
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
                        .foregroundColor(GlassTheme.textSecondary)
                }

                messageMarkdown
                    .environment(\.messageTypography, MessageTypography(points: 13))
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
            .equatable()
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Text(message.senderName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(GlassTheme.textPrimary)

                    if message.isError {
                        Text(message.wasStopped == true ? "已停止" : "执行出错")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(GlassTheme.errorTextColor(scheme))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(GlassTheme.appleRed.opacity(scheme == .dark ? 0.16 : 0.11))
                            )
                    } else if isOrchestrator && message.senderName != "总控" {
                        Text("总控")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(GlassTheme.textSecondary)
                    }

                    if message.isStreaming {
                        LiveTelemetry(
                            live: liveState, startedAt: liveState?.startedAt ?? message.timestamp,
                            phase: liveState?.phase ?? (message.content.isEmpty ? .waiting : .writing),
                            suspended: suspendClock
                        )
                        .equatable()
                    } else if let dur = message.durationSeconds {
                        Text(String(format: "%.1fs", dur))
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundColor(GlassTheme.textSecondary)
                    }

                    if let badgeText = modelBadgeText {
                        Text(badgeText)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(GlassTheme.textSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
                    }

                    Spacer(minLength: 5)

                    if !message.isStreaming && !message.content.isEmpty {
                        CopyReplyButton(text: message.content)
                    }
                    Text(formatTime(message.timestamp))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundColor(GlassTheme.textSecondary)
                        .fixedSize()
                }
                .lineLimit(1)

                let steps = visibleActivities
                let answer = decisionStore == nil ? message.content : message.answerBody
                if !steps.isEmpty {
                    let showLive = message.isStreaming && answer.isEmpty && (liveState?.phase.showsTyping ?? true)
                    ReplyProgressView(steps: steps, isStreaming: showLive, accent: accentColor)
                        .equatable()
                        .id(showLive)
                }

                if !answer.isEmpty || !message.fileCards.isEmpty || message.relayTarget != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        AgentMessageBodyContent(
                            message: message, content: answer, playback: playback,
                            onOpenFile: onOpenFile,
                            onRevealFile: onRevealFile
                        )
                        .equatable()
                    }
                    .padding(.horizontal, 15)
                    .padding(.vertical, 12)
                    .adaptiveChatSurface(cornerRadius: 18, isError: message.isError)
                }
                if let decisionStore, let decisionRoomID, let decisionDraft, let decision = message.decision,
                   playback == nil || answer.isEmpty || playback?.completed == answer {
                    ReplyDecisionCard(store: decisionStore, roomID: decisionRoomID, replyID: message.id,
                                      authorID: message.agentId, decision: decision, draft: decisionDraft)
                }
                if message.isStreaming && (liveState?.phase.showsTyping ?? true) {
                    TypingBubble(label: message.senderName + (liveState?.phase.label(idleSeconds: 0) ?? "正在回复"))
                        .equatable()
                }
            }
            .frame(maxWidth: aiBubbleMaxWidth, alignment: .leading)

            Spacer(minLength: 44)
        }
    }

    // MARK: - Finder-Like File Cards

    private var fileCardsStrip: some View {
        FileCardsStripView(
            cards: message.fileCards,
            onOpenFile: onOpenFile,
            onRevealFile: onRevealFile
        )
    }

    // MARK: - Formatting Helpers

    @ViewBuilder private var messageMarkdown: some View {
        MessageMarkdownView(content: message.content, isStreaming: message.isStreaming)
    }

    @MainActor private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private func formatTime(_ date: Date) -> String {
        Self.timeFormatter.string(from: date)
    }
}

/// A periodic SwiftUI timeline inside a live row can schedule a second
/// layout on each incoming chunk. Tick only this label once per second.
/// Elapsed time uses the real start date, including time spent inactive.
private struct LiveTelemetry: View, Equatable {
    let live: LiveChatMessage?
    let startedAt: Date
    let phase: LiveChatMessage.Phase
    let suspended: Bool

    @Environment(\.scenePhase) private var scene
    @State private var now = Date()

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.live === rhs.live && lhs.startedAt == rhs.startedAt &&
            lhs.phase == rhs.phase && lhs.suspended == rhs.suspended
    }

    var body: some View {
        let ticking = !suspended && scene == .active
        label(at: now)
            .task(id: ticking) {
                guard ticking else { return }
                while !Task.isCancelled {
                    let instant = Date()
                    if abs(instant.timeIntervalSince(now)) > 0.05 { now = instant }
                    // Align to the reply's elapsed seconds and avoid timer drift.
                    let age = max(0, instant.timeIntervalSince(startedAt))
                    let delay = max(0.1, 1 - age.truncatingRemainder(dividingBy: 1))
                    do { try await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(60)) }
                    catch { return }
                }
            }
    }

    private func label(at now: Date) -> some View {
        let elapsed = max(0, Int(now.timeIntervalSince(startedAt)))
        let lastEvent = live?.lastEventAt ?? startedAt
        let idle = max(0, Int(now.timeIntervalSince(lastEvent)))
        let state = phase
        let label = state.label(idleSeconds: idle)

        let ratePart: String = {
            if state == .writing, idle < 20, let rate = live?.estimatedTokensPerSecond(at: now), rate >= 1 {
                return " · ~\(Int(round(rate))) tok/s"
            }
            return ""
        }()

        let thinkTokPart: String = {
            if let tk = live?.liveThinkingTokens, tk > 0 {
                return " · 思考 \(UsageDashboardView.formatCompactTokens(tk))"
            }
            return ""
        }()

        return Text("\(label) \(elapsed)s\(ratePart)\(thinkTokPart)")
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundColor(idle >= 20 && state.showsTyping ? GlassTheme.appleOrange : GlassTheme.textSecondary)
            .lineLimit(1)
    }
}

@MainActor
enum MarkdownRenderCache {
    private final class Entry {
        let text: AttributedString
        init(_ text: AttributedString) { self.text = text }
    }

    private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 240
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    static func cached(for text: String) -> AttributedString? {
        cache.object(forKey: text as NSString)?.text
    }

    static func store(_ rendered: AttributedString, for text: String) {
        cache.setObject(Entry(rendered), forKey: text as NSString, cost: max(1, text.utf8.count * 3))
    }

    nonisolated static func needsInlineParsing<S: StringProtocol>(_ text: S) -> Bool {
        text.utf8.contains { byte in
            switch byte {
            case 33, 38, 42, 60, 91, 92, 95, 96, 126: return true
            default: return false
            }
        }
    }

    nonisolated private static func parse(_ text: String) -> AttributedString {
        guard needsInlineParsing(text) else { return AttributedString(text) }
        return (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    static func inlineMarkdown(_ text: String, isStreaming: Bool) -> AttributedString {
        if !isStreaming, let cached = cached(for: text) { return cached }
        let formatted = parse(text)
        if !isStreaming { store(formatted, for: text) }
        return formatted
    }

    static func forReveal(_ text: String, terminal: Bool) async -> AttributedString {
        if let cached = cached(for: text) { return cached }
        if text.utf8.count <= 4_096 { return inlineMarkdown(text, isStreaming: !terminal) }
        let task = Task.detached(priority: .userInitiated) { parse(text) }
        let value = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if terminal && !Task.isCancelled { store(value, for: text) }
        return value
    }
}

struct MessageMarkdownView: View {
    let content: String
    let isStreaming: Bool

    var body: some View {
        // Keep the same incremental view across the live 4 KiB formatting boundary.
        if !isStreaming, content.utf8.count <= 4_096 {
            Text(MarkdownRenderCache.inlineMarkdown(content, isStreaming: isStreaming))
        } else {
            IncrementalMarkdown(content: content, isStreaming: isStreaming)
        }
    }
}

private struct AgentMessageBodyContent: View, Equatable {
    let message: ChatMessage
    let content: String
    let playback: ReplyPlayback?
    let onOpenFile: (FileCardItem) -> Void
    let onRevealFile: (FileCardItem) -> Void

    @Environment(\.colorScheme) private var scheme

    nonisolated static func == (lhs: AgentMessageBodyContent, rhs: AgentMessageBodyContent) -> Bool {
        guard !lhs.message.isStreaming, !rhs.message.isStreaming else { return false }
        return lhs.message == rhs.message && lhs.content == rhs.content && lhs.playback === rhs.playback
    }

    var body: some View {
        if !content.isEmpty {
            let color = message.isError ? GlassTheme.errorTextColor(scheme) : GlassTheme.textPrimary
            Group {
                if let playback {
                    PacedReplyText(playback: playback, content: content, streaming: message.isStreaming)
                } else {
                    MessageMarkdownView(content: content, isStreaming: message.isStreaming)
                }
            }
                .environment(\.messageTypography, MessageTypography(color: color))
                .font(.system(size: 13.5, weight: .regular))
                .foregroundColor(color)
                .textSelection(.enabled)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
        }

        if !message.fileCards.isEmpty {
            FileCardsStripView(
                cards: message.fileCards,
                onOpenFile: onOpenFile,
                onRevealFile: onRevealFile
            )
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

}

private struct FileCardsStripView: View {
    let cards: [FileCardItem]
    let onOpenFile: (FileCardItem) -> Void
    let onRevealFile: (FileCardItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(cards) { card in
                FinderFileCardRow(
                    card: card,
                    iconName: iconForFile(card.fileName),
                    sizeLabel: formatBytes(card.sizeBytes),
                    onOpen: { onOpenFile(card) },
                    onReveal: { onRevealFile(card) }
                )
            }
        }
        .padding(.top, 2)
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

/// Keep completed paragraphs out of the layout work for a changing tail.
/// Final answers and VoiceOver always receive one contiguous text value.
private struct IncrementalMarkdown: View {
    let content: String
    let isStreaming: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var formatted: Formatted?

    private struct Formatted {
        let source: String
        let rendered: AttributedString
        let separate: AttributedString?

        init(_ source: String, _ rendered: AttributedString, split: Bool = false) {
            self.source = source
            self.rendered = rendered
            // The VStack represents one line break. Preserve all other blank lines.
            if split, rendered.characters.last == "\n" {
                let end = rendered.characters.index(before: rendered.endIndex)
                separate = AttributedString(rendered[..<end])
            } else {
                separate = nil
            }
        }
    }

    private struct RenderingRequest: Equatable {
        let complete: String?
        let streamedBucket: Int
    }

    private var request: RenderingRequest? {
        guard content.utf8.count > 4_096 else { return nil }
        return RenderingRequest(complete: isStreaming ? nil : content,
                                streamedBucket: isStreaming ? content.utf8.count / 8_192 : 0)
    }

    var body: some View {
        let text = segments
        VStack(alignment: .leading, spacing: 4) {
            if let prefix = text.prefix {
                // Let the compositor reuse the stable glyphs when only the
                // trailing paragraph changes in a long, scrolling message.
                MessageGlyphs(value: prefix, sourceBytes: content.utf8.count, stable: true)
            }
            MessageGlyphs(value: text.tail, sourceBytes: content.utf8.count)
        }
        .task(id: request) {
            guard let request else {
                if formatted != nil { formatted = nil }
                return
            }
            let source: String
            if let complete = request.complete {
                if let cached = MarkdownRenderCache.cached(for: complete) {
                    if formatted?.source != complete { formatted = Formatted(complete, cached) }
                    return
                }
                source = complete
            } else if let boundary = paragraphEnd {
                source = String(content[..<boundary])
                guard source != formatted?.source else { return }
            } else {
                return
            }
            // A corrected snapshot can replace the entire prefix. Reuse only
            // byte-identical text ending on a valid character boundary.
            let suffix = isStreaming ? formatted.flatMap { Self.tail(in: source, after: $0.source) } : nil
            let prefix = suffix == nil ? nil : formatted?.rendered
            let unformatted = suffix.map(String.init) ?? source
            let work = Task.detached(priority: .utility) {
                guard !Task.isCancelled else { return AttributedString() }
                guard MarkdownRenderCache.needsInlineParsing(unformatted) else { return AttributedString(unformatted) }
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
            var preview = prefix ?? AttributedString()
            preview.append(rendered)
            if request.complete != nil {
                MarkdownRenderCache.store(preview, for: source)
            }
            formatted = Formatted(source, preview, split: request.streamedBucket > 0 && source.utf8.count >= 4_096)
        }
    }

    private var paragraphEnd: String.Index? {
        if let end = content.range(of: "\n\n", options: .backwards)?.upperBound { return end }
        // Single line breaks are also safe to split in plain text. Keep markup
        // together when no paragraph boundary has been received.
        guard content.utf8.count >= 8_192, let line = content.lastIndex(of: "\n") else { return nil }
        let end = content.index(after: line)
        return MarkdownRenderCache.needsInlineParsing(content[..<end]) ? nil : end
    }

    private static func tail(in text: String, after prefix: String) -> Substring? {
        guard text.utf8.starts(with: prefix.utf8),
              let end = text.utf8.index(text.utf8.startIndex, offsetBy: prefix.utf8.count,
                                        limitedBy: text.utf8.endIndex).flatMap({ String.Index($0, within: text) })
        else { return nil }
        return text[end...]
    }

    private var segments: (prefix: AttributedString?, tail: AttributedString) {
        if content.utf8.count <= 4_096 {
            let rendered = MarkdownRenderCache.inlineMarkdown(content, isStreaming: isStreaming)
            // Preserve inline markup that crosses a paragraph. Split only the
            // rendered glyphs, never the source. A final or accessible reply
            // remains one selectable value.
            guard isStreaming, !voiceOver, content.utf8.count >= 1_024,
                  let gap = rendered.range(of: "\n\n", options: .backwards),
                  gap.upperBound < rendered.endIndex else { return (nil, rendered) }
            let end = rendered.characters.index(before: gap.upperBound)
            return (AttributedString(rendered[..<end]), AttributedString(rendered[gap.upperBound...]))
        }
        if !isStreaming {
            if let cached = MarkdownRenderCache.cached(for: content) { return (nil, cached) }
            if let formatted, content == formatted.source { return (nil, formatted.rendered) }
            return (nil, AttributedString(content))
        }
        guard let formatted, let suffix = Self.tail(in: content, after: formatted.source) else {
            return (nil, AttributedString(content))
        }
        // Empty Text has different metrics from a trailing line break.
        // Keep the last break intact until there is a real tail to display.
        if suffix.isEmpty { return (nil, formatted.rendered) }
        if let prefix = formatted.separate, !voiceOver {
            return (prefix, AttributedString(suffix))
        }
        var value = formatted.rendered
        value.append(AttributedString(suffix))
        return (nil, value)
    }
}

private struct FinderFileCardRow: View {
    let card: FileCardItem
    let iconName: String
    let sizeLabel: String
    let onOpen: () -> Void
    let onReveal: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HStack(spacing: 6) {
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
                            .truncationMode(.middle)
                        Text(sizeLabel)
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundColor(GlassTheme.textTertiary)
                    }

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    onOpen()
                } label: {
                    Label("打开文件", systemImage: "doc")
                }
                Button {
                    onReveal()
                } label: {
                    Label("打开所在位置", systemImage: "folder")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(GlassTheme.textSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background(
            shape
                .fill(GlassTheme.detailCanvasBackground(scheme).opacity(scheme == .dark ? 0.72 : 0.90))
                .overlay(
                    shape.strokeBorder(GlassTheme.hairlineSubtle(scheme), lineWidth: 0.6)
                )
        )
        .contextMenu {
            Button {
                onOpen()
            } label: {
                Label("打开文件", systemImage: "doc")
            }
            Button {
                onReveal()
            } label: {
                Label("打开所在位置", systemImage: "folder")
            }
        }
    }
}
