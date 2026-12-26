import Combine
import Foundation
import Synchronization

/// Public steps are display-only. A reasoning signal carries no text.
enum ReplyProgressEvent: Sendable, Equatable {
    case thinking
    case outputEnded
    case step(ToolActivity, clearsDraft: Bool = false)
    case replaceDraft(String)
}

extension ToolActivity {
    static let historyLimit = 32
    static let labelLimit = 512

    /// Bound bytes as well as characters, even for one very long combining sequence.
    static func shortLabel(_ value: String) -> String {
        let bytes = value.utf8
        var end = bytes.prefix(2048).endIndex
        while end != bytes.endIndex && bytes[end] & 0xc0 == 0x80 { end = bytes.index(before: end) }
        let prefix = String(decoding: bytes[..<end], as: UTF8.self)
        let text = prefix.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard end == bytes.endIndex, text.count <= labelLimit else {
            return String(text.prefix(labelLimit - 1)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return text
    }
}

extension Array where Element == ToolActivity {
    /// Keep one entry per public snapshot, stable across multiple parser flushes.
    mutating func record(_ step: ToolActivity) {
        guard !step.label.isEmpty else { return }
        if let index = lastIndex(where: { $0.id == step.id }) {
            self[index].label = step.label
        } else {
            append(step)
            if count > ToolActivity.historyLimit { removeFirst(count - ToolActivity.historyLimit) }
        }
    }
}

final class PendingChatEvents: Sendable {
    struct Batch: Sendable {
        var text = ""
        var replacesText = false
        var activities: [ToolActivity] = []
        var liveUsage: TokenUsageSnapshot?
        var phase: LiveChatMessage.Phase?
        var saveRequested = false
        var isEmpty: Bool { phase == nil && liveUsage == nil && !saveRequested }
        var hasVisibleChanges: Bool { replacesText || !text.isEmpty || !activities.isEmpty }
    }

    private let batch = Mutex(Batch())
    private let channel = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var notifications: AsyncStream<Void> { channel.stream }

    /// Signal once per empty-to-nonempty transition. The single buffered element is a wake-up,
    /// never an output chunk, so a slow consumer still receives every character in drain().
    private func enqueue(_ change: (inout Batch) -> Void) {
        let notify = batch.withLock { pending in
            let wasEmpty = pending.isEmpty
            change(&pending)
            return wasEmpty
        }
        if notify { channel.continuation.yield(()) }
    }

    func requestSave() { enqueue { $0.saveRequested = true } }
    func finish() { channel.continuation.finish() }

    func append(text: String) {
        guard !text.isEmpty else { return }
        enqueue {
            $0.text += text
            $0.phase = .writing
        }
    }

    func append(progress: ReplyProgressEvent) {
        enqueue { current in
            switch progress {
            case .outputEnded:
                current.phase = .finishing
            case .thinking:
                current.phase = .thinking
            case let .step(step, clearsDraft):
                if clearsDraft {
                    current.replacesText = true
                    current.text = ""
                }
                current.activities.record(step)
                current.phase = .working
            case let .replaceDraft(replacement):
                current.replacesText = true
                current.text = replacement
                current.phase = replacement.isEmpty ? .working : .writing
            }
        }
    }

    func append(activity: String) {
        append(progress: .step(ToolActivity(label: ToolActivity.shortLabel(activity))))
    }

    func update(usage: TokenUsageSnapshot) {
        enqueue { $0.liveUsage = usage }
    }

    func drain() -> Batch {
        batch.withLock { pending in
            let current = pending
            pending = Batch()
            return current
        }
    }
}

@MainActor
public final class LiveChatMessage: ObservableObject {
    public enum Phase: Sendable, Equatable {
        case waiting, thinking, working, writing, finishing, stopping

        public var showsTyping: Bool { self != .finishing && self != .stopping }

        public func label(idleSeconds: Int) -> String {
            if showsTyping && idleSeconds >= 20 { return "等待响应" }
            switch self {
            case .waiting: return "等待回复"
            case .thinking: return "思考中"
            case .working: return "处理中"
            case .writing: return "正在输入"
            case .finishing: return "正在收尾"
            case .stopping: return "正在停止"
            }
        }
    }

    let roomId: UUID
    public let startedAt: Date
    @Published public private(set) var message: ChatMessage
    @Published public private(set) var phase: Phase = .waiting
    // The one-second telemetry label reads these values. No view invalidation per token counter.
    public private(set) var lastEventAt: Date
    public private(set) var firstStreamAt: Date?
    public private(set) var streamedChars: Int = 0
    public private(set) var liveThinkingTokens: Int = 0
    public private(set) var liveOutputTokens: Int = 0

    init(_ message: ChatMessage, roomId: UUID, startedAt: Date = Date()) {
        self.message = message
        self.roomId = roomId
        self.startedAt = startedAt
        self.lastEventAt = startedAt
    }

    func stopTyping(cancelled: Bool) {
        let next: Phase = cancelled ? .stopping : .finishing
        if phase != .stopping && phase != next { phase = next }
    }

    func append(_ batch: PendingChatEvents.Batch) {
        if let usage = batch.liveUsage {
            liveThinkingTokens = max(usage.thinkingTokens, liveThinkingTokens)
            liveOutputTokens = max(usage.outputTokens, liveOutputTokens)
        }
        if let next = batch.phase {
            lastEventAt = Date()
            if phase.showsTyping && phase != next { phase = next }
        }
        guard batch.hasVisibleChanges else { return }
        var updated = message
        if batch.replacesText {
            updated.content = batch.text
            streamedChars = batch.text.count
            firstStreamAt = batch.text.isEmpty ? nil : Date()
        } else if !batch.text.isEmpty {
            if firstStreamAt == nil { firstStreamAt = Date() }
            streamedChars += batch.text.count
            updated.content += batch.text
        }
        for step in batch.activities { updated.activities.record(step) }
        message = updated
    }

    public func estimatedTokensPerSecond(at now: Date) -> Double? {
        guard let first = firstStreamAt else { return nil }
        let span = max(0.6, now.timeIntervalSince(first))
        let effective = liveOutputTokens > 0 ? liveOutputTokens : Int(Double(streamedChars) * 0.72)
        guard effective >= 4 else { return nil }
        return Double(effective) / span
    }
}
