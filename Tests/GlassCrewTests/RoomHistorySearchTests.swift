import Foundation
import Testing
@testable import GlassCrewCore

struct RoomHistorySearchTests {
    @Test func fullTranscriptFindsUnloadedMessagesAndKeepsResultsLocal() throws {
        var history = (0..<10_000).map { i in
            ChatMessage(senderType: .user, senderName: "我", content: "第 \(i) 条")
        }
        history[3].content = "早期的 QA-🫧 记录"
        history[9989].content = "较新的 qa-🫧 记录"
        history[4].thinkingContent = "QA-🫧"
        let snapshot = RoomHistorySearch(messages: history)
        history[3].content = "changed after opening"
        let indices = try snapshot.matches(" qa-🫧\n")
        #expect(indices == [9989, 3])
        #expect(snapshot.context(around: 3) == 1..<6)
        #expect(snapshot.context(around: 0) == 0..<3)
        #expect(snapshot.context(around: 9999) == 9997..<10000)
        #expect(snapshot.context(around: -1).isEmpty)
        #expect(try RoomHistorySearch(messages: []).matches("").isEmpty)
        #expect(try snapshot.matches("  ").count == 10_000)
    }

    @Test func authorIdentitySurvivesRenamesAndSameDisplayName() throws {
        let rows = [("x", "甲"), ("x", "乙"), ("y", "乙")].map { id, name in
            ChatMessage(senderType: .agent, agentId: id, senderName: name, content: "hello")
        }
        let snapshot = RoomHistorySearch(messages: rows)
        let authors = snapshot.authors
        try #require(authors.count == 2)
        #expect(authors[0].name != authors[1].name)
        #expect(try snapshot.matches("HELLO", author: authors[0].id) == [2])
        #expect(try snapshot.matches("", author: authors[1].id) == [1, 0])
        #expect(try snapshot.matches("hello", author: "missing").isEmpty)
    }

    @Test func filtersUseCalendarDaysAndExcludeTheNextMidnight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        let next = try #require(calendar.date(byAdding: .day, value: 1, to: day))
        let messages = [day.addingTimeInterval(-1), day, next.addingTimeInterval(-1), next].map {
            ChatMessage(senderType: .user, senderName: "我", content: "跨天", timestamp: $0)
        }
        let snapshot = RoomHistorySearch(messages: messages)
        let author = try #require(snapshot.authors.first)
        #expect(try snapshot.matches("天", author: author.id, day: day, calendar: calendar) == [2, 1])
        #expect(try snapshot.matches("", day: next, calendar: calendar) == [3])
        #expect(try snapshot.matches("不存在", day: day, calendar: calendar).isEmpty)
    }

    @Test func cancelledSearchDoesNotReplaceTheNextResult() async throws {
        let rows = (0..<10000).map { ChatMessage(senderType: .user, senderName: "我", content: "复查-\($0)-") }
        let snapshot = RoomHistorySearch(messages: rows)
        let outcome = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try snapshot.matches("复查")
                return false
            } catch is CancellationError { return true }
            catch { return false }
        }.value
        #expect(outcome)
        #expect(try snapshot.matches("复查-4-") == [4])
        #expect(snapshot.messages.suffix(160).map(\.id) == rows.suffix(160).map(\.id))
    }
}
