import SwiftUI
import GlassCrewCore

/// Transient state for a row that was *seen live* in this window. Never placed on the
/// store or on disk. The same reference survives the live-to-final SwiftUI branch change.
@Observable @MainActor
final class ReplyPlayback {
    static let maximumBytes = 32_768
    private(set) var completed = ""
    private(set) var partial = AttributedString()
    private(set) var bypassed = false
    @ObservationIgnored private var source = ""
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var prefixLength = 0

    // Distinguish a one-shot block from a provider that is already
    // streaming. Restarting a reveal for every other chunk repeats Markdown
    // parsing and can briefly replace the existing text with an empty frame.
    @ObservationIgnored private var arrival: (bytes: Int, time: ContinuousClock.Instant)?

    func isContinuous(_ text: String, at instant: ContinuousClock.Instant = .now) -> Bool {
        guard let arrival, arrival.bytes != text.utf8.count else { return false }
        return instant >= arrival.time && arrival.time.duration(to: instant) <= .milliseconds(220)
    }

    func noteArrival(_ text: String, at instant: ContinuousClock.Instant = .now) {
        let bytes = text.utf8.count
        if arrival?.bytes != bytes { arrival = (bytes, instant) }
    }

    func skip() {
        if !source.isEmpty { finish(source) }
        bypassed = true
    }

    func finish(_ text: String) {
        if text.isEmpty { arrival = nil }
        guard completed != text || !source.isEmpty else { return }
        generation += 1
        source = ""
        prefixLength = 0
        completed = text
        partial = AttributedString()
    }

    /// Small real deltas appear at their native cadence. Use elapsed time instead of a
    /// per-character queue, so a slow frame catches up and a stopped stream has no backlog.
    func play(_ text: String, terminal: Bool) async {
        guard !Task.isCancelled, !bypassed, completed != text else { return }
        generation += 1
        let ticket = generation
        guard text.utf8.count <= Self.maximumBytes,
              text.hasPrefix(completed), source.isEmpty || text.hasPrefix(source) || (terminal && source.hasPrefix(text)) else {
            finish(text)
            return
        }
        let continuing = !source.isEmpty
        let added = text.utf8.count - completed.utf8.count
        // Repeated actual deltas outrank a synthetic reveal. Never let a second
        // provider chunk restart the timer and leave a growing queue of hidden text.
        if (!continuing && added < 20) || (continuing && source != text && !terminal) {
            finish(text)
            return
        }
        // Parse a block once. Slice formatted characters (including emoji clusters), never
        // partial Markdown delimiters. The final rendering reuses the existing bounded cache.
        let rendered = await MarkdownRenderCache.forReveal(text, terminal: terminal)
        guard !Task.isCancelled, ticket == generation, !bypassed else { return }
        let length = rendered.characters.count
        var start = continuing ? prefixLength : 0
        if !continuing, !completed.isEmpty {
            start = await MarkdownRenderCache.forReveal(completed, terminal: false).characters.count
            guard !Task.isCancelled, ticket == generation, !bypassed else { return }
        }
        let count = length - start
        guard count > 9 else { finish(text); return }
        source = text
        let seconds = min(3.2, 0.18 + Double(min(220, count)) / 142 + Double(max(0, count - 220)) / 700)
        let started = CACurrentMediaTime()
        let interval: Duration = count > 1300 ? .milliseconds(65) : .milliseconds(40)
        var cursor = rendered.characters.index(rendered.startIndex, offsetBy: start)
        prefixLength = start
        while !Task.isCancelled, ticket == generation, !bypassed {
            let fraction = min(1, max(0, (CACurrentMediaTime() - started) / seconds))
            let target = start + max(min(count, 3), Int(Double(count) * fraction))
            if target >= length { finish(text); return }
            if target > prefixLength {
                cursor = rendered.characters.index(cursor, offsetBy: target - prefixLength)
                prefixLength = target
                partial = AttributedString(rendered[..<cursor])
            }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }
}

struct PacedReplyText: View {
    let playback: ReplyPlayback
    let content: String
    let streaming: Bool
    @AppStorage("glasscrew.smoothReplies") private var smooth = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scene
    @Environment(\.followingReply) private var following
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    private struct Request: Equatable {
        let content: String
        let immediate: Bool
    }

    var body: some View {
        let small = content.utf8.count - playback.completed.utf8.count < 20 ||
            (content.utf8.count < 64 && content.count <= 9)
        let immediate = small || (streaming && playback.isContinuous(content))
            || !smooth || reduceMotion || scene != .active || !following || playback.bypassed
            || content.utf8.count > ReplyPlayback.maximumBytes || voiceOver
        let request = Request(content: content, immediate: immediate)
        Group {
            if immediate || playback.completed == content {
                MessageMarkdownView(content: content, isStreaming: streaming)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    MessageGlyphs(value: playback.partial, sourceBytes: content.utf8.count)
                    Button("显示全文") { playback.skip() }
                        .buttonStyle(.link)
                        .font(.system(size: 11.5, weight: .medium))
                        .help("立即显示本条已收到的内容")
                }
            }
        }
        .task(id: request) {
            guard !Task.isCancelled else { return }
            if streaming { playback.noteArrival(content) }
            if immediate { playback.finish(content) }
            else { await playback.play(content, terminal: !streaming) }
        }
    }
}

private struct FollowingReplyKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var followingReply: Bool {
        get { self[FollowingReplyKey.self] }
        set { self[FollowingReplyKey.self] = newValue }
    }
}

/// Only a mounted streaming row owns playback. Reopening a conversation, scrolling
/// back through history and cancelled or failed responses always display complete text.
struct TimelineMessageRow: View {
    let store: OrchestratorStore
    let roomID: UUID
    let message: ChatMessage
    let agent: AgentConfig?
    let isOrchestrator: Bool
    let canvasWidth: CGFloat
    let draft: DecisionDraft?
    @State private var playback: ReplyPlayback?

    init(store: OrchestratorStore, roomID: UUID, message: ChatMessage, agent: AgentConfig?,
         isOrchestrator: Bool, canvasWidth: CGFloat, draft: DecisionDraft?) {
        self.store = store
        self.roomID = roomID
        self.message = message
        self.agent = agent
        self.isOrchestrator = isOrchestrator
        self.canvasWidth = canvasWidth
        self.draft = draft
        let waiting = message.isStreaming && store.liveMessage(for: message.id)?.message.content.isEmpty == true
        _playback = State(initialValue: waiting ? ReplyPlayback() : nil)
    }

    var body: some View {
        if message.isStreaming, let live = store.liveMessage(for: message.id) {
            LiveMessageBubble(live: live, agent: agent, isOrchestrator: isOrchestrator, canvasWidth: canvasWidth,
                              onOpenFile: store.openFileCard, onRevealFile: store.revealFileCard, playback: playback)
        } else {
            let resolved = message.decision != nil && draft == nil
            let presentation = message.isError || message.wasStopped == true || resolved ? nil : playback
            MessageBubbleView(message: message, agent: agent, isOrchestrator: isOrchestrator,
                              canvasWidth: canvasWidth, onOpenFile: store.openFileCard, onRevealFile: store.revealFileCard,
                              playback: presentation, decisionStore: draft != nil || message.mayRecoverText ? store : nil,
                              decisionRoomID: roomID, decisionDraft: draft)
                .equatable()
        }
    }
}
