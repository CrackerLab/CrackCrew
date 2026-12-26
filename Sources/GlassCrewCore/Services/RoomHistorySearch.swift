import Foundation

/// A read-only snapshot of just one transcript. The caller retains its original
/// pagination and scroll view while displaying a bounded window around a hit.
public struct RoomHistorySearch: Sendable {
    public struct Author: Hashable, Identifiable, Sendable {
        public let id: String
        public let name: String
    }

    public let messages: [ChatMessage]
    public let authors: [Author]

    public init(messages: [ChatMessage]) {
        self.messages = messages
        var seen = Set<String>()
        var names = Set<String>()
        var authors: [Author] = []
        for message in messages.reversed() {
            let key = Self.key(message)
            guard seen.insert(key).inserted else { continue }
            let base = message.senderName.isEmpty ? "未命名成员" : message.senderName
            var name = base
            var n = 1
            while !names.insert(name).inserted {
                n += 1
                name = "\(base)（\(n)）"
            }
            authors.append(Author(id: key, name: name))
        }
        self.authors = authors
    }

    private static func key(_ message: ChatMessage) -> String {
        let kind = message.senderType.rawValue
        if message.senderType == .user || message.senderType == .system { return kind }
        if let id = message.agentId { return kind + ":id:" + id }
        return kind + ":name:" + message.senderName
    }

    /// Newest first. End-of-day is exclusive, including across daylight saving changes.
    public func matches(_ text: String, author: String? = nil, day: Date? = nil,
                        calendar: Calendar = .current) throws -> [Int] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let interval = day.flatMap { calendar.dateInterval(of: .day, for: $0) }
        var result: [Int] = []
        for index in messages.indices.reversed() {
            if index.isMultiple(of: 32) { try Task.checkCancellation() }
            let message = messages[index]
            if let interval, message.timestamp < interval.start || message.timestamp >= interval.end { continue }
            if let author, author != Self.key(message) { continue }
            if !query.isEmpty && !message.content.localizedStandardContains(query) { continue }
            result.append(index)
        }
        try Task.checkCancellation()
        return result
    }

    public func context(around index: Int) -> Range<Int> {
        guard messages.indices.contains(index) else { return 0..<0 }
        return max(0, index - 2)..<min(messages.count, index + 3)
    }
}
