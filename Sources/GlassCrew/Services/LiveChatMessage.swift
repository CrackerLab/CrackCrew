import Combine
import Foundation

final class PendingChatEvents: @unchecked Sendable {
    struct Batch {
        var text = ""
        var activities: [String] = []
    }

    private let lock = NSLock()
    private var batch = Batch()

    func append(text: String) {
        lock.withLock { batch.text += text }
    }

    func append(activity: String) {
        lock.withLock { batch.activities.append(activity) }
    }

    func drain() -> Batch {
        lock.withLock {
            let current = batch
            batch = Batch()
            return current
        }
    }
}

@MainActor
final class LiveChatMessage: ObservableObject {
    let roomId: UUID
    @Published private(set) var message: ChatMessage

    init(_ message: ChatMessage, roomId: UUID) {
        self.message = message
        self.roomId = roomId
    }

    func append(_ batch: PendingChatEvents.Batch) {
        guard !batch.text.isEmpty || !batch.activities.isEmpty else { return }
        var updated = message
        updated.content += batch.text
        for label in batch.activities where updated.activities.last?.label != label {
            updated.activities.append(ToolActivity(label: label))
        }
        message = updated
    }
}
