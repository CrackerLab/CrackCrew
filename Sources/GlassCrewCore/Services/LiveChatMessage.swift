import Combine
import Foundation
import Synchronization

final class PendingChatEvents: Sendable {
    struct Batch: Sendable {
        var text = ""
        var thinking = ""
        var activities: [String] = []
        var liveUsage: TokenUsageSnapshot? = nil
    }

    private let batch = Mutex(Batch())

    func append(text: String) {
        batch.withLock { $0.text += text }
    }

    func append(thinking: String) {
        batch.withLock { $0.thinking += thinking }
    }

    func append(activity: String) {
        batch.withLock { $0.activities.append(activity) }
    }

    func update(usage: TokenUsageSnapshot) {
        batch.withLock { $0.liveUsage = usage }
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
    let roomId: UUID
    public let startedAt: Date
    @Published public private(set) var message: ChatMessage
    @Published public private(set) var lastEventAt: Date
    @Published public private(set) var firstStreamAt: Date?
    @Published public private(set) var streamedChars: Int = 0
    @Published public private(set) var liveThinkingTokens: Int = 0
    @Published public private(set) var liveOutputTokens: Int = 0

    init(_ message: ChatMessage, roomId: UUID, startedAt: Date = Date()) {
        self.message = message
        self.roomId = roomId
        self.startedAt = startedAt
        self.lastEventAt = startedAt
    }

    func append(_ batch: PendingChatEvents.Batch) {
        let hasDelta = !batch.text.isEmpty || !batch.thinking.isEmpty || !batch.activities.isEmpty || batch.liveUsage != nil
        guard hasDelta else { return }

        let now = Date()
        lastEventAt = now
        var updated = message

        if !batch.thinking.isEmpty {
            if firstStreamAt == nil { firstStreamAt = now }
            streamedChars += batch.thinking.count
            let current = updated.thinkingContent ?? ""
            let merged = current + batch.thinking
            updated.thinkingContent = merged.count > 8000 ? String(merged.suffix(8000)) : merged
        }

        if !batch.text.isEmpty {
            if firstStreamAt == nil { firstStreamAt = now }
            streamedChars += batch.text.count
            updated.content += batch.text
        }

        for label in batch.activities where updated.activities.last?.label != label {
            updated.activities.append(ToolActivity(label: label))
        }

        if let usage = batch.liveUsage {
            if usage.thinkingTokens > liveThinkingTokens {
                liveThinkingTokens = usage.thinkingTokens
            }
            if usage.outputTokens > liveOutputTokens {
                liveOutputTokens = usage.outputTokens
            }
        }

        message = updated
    }

    /// Estimated real-time token/sec throughput once thinking or answer streaming has started.
    public func estimatedTokensPerSecond(at now: Date) -> Double? {
        guard let first = firstStreamAt else { return nil }
        let span = max(0.6, now.timeIntervalSince(first))
        let reportedTokens = liveOutputTokens + liveThinkingTokens
        let approxFromChars = Int(Double(streamedChars) * 0.72)
        let effective = max(reportedTokens, approxFromChars)
        guard effective >= 4 else { return nil }
        return Double(effective) / span
    }
}
