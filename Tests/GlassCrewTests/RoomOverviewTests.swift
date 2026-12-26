import Foundation
import Testing
@testable import GlassCrewCore

struct RoomOverviewTests {
    private func reply(_ id: String = "alpha", duration: Double? = nil) -> ChatMessage {
        ChatMessage(senderType: .agent, agentId: id, senderName: id, content: "已处理", durationSeconds: duration)
    }

    private func room(_ rows: [ChatMessage]) -> TaskRoom {
        var room = TaskRoom(title: "测试组", folderName: UUID().uuidString)
        room.messages = rows
        return room
    }

    private func entry(_ room: UUID, _ agent: String = "alpha", input: Int, cache: Int = 0,
                       output: Int, reported: Bool? = nil) -> UsageLedgerEntry {
        let usage = TokenUsageSnapshot(inputTokens: input, outputTokens: output, cacheReadTokens: cache)
        return UsageLedgerEntry(roomId: room, roomTitle: "群", agentId: agent, agentName: "甲",
                                driver: .codexCLI, modelId: "model", usage: usage, durationSeconds: 2,
                                usageReported: reported)
    }

    @Test func failedTurnNeverDisplaysACompletedReplyOrZeroSeconds() throws {
        var row = reply()
        row.isError = true
        row.resolvedModel = "gpt-6.3-astra"
        let history = RoomOverviewHistory(room: room([row]))
        let stat = try #require(history.activity["alpha"])
        #expect(stat.replies == 0 && stat.failures == 1 && stat.observedSeconds == nil)
        #expect(stat.status == "失败 1 次")
        #expect(stat.detail.contains("gpt-6.3-astra"))
    }

    @Test func stoppedErrorsAndStreamingMessagesAreSeparate() throws {
        var stopped = reply()
        stopped.wasStopped = true
        stopped.isError = true
        var streaming = reply()
        streaming.isStreaming = true
        var rejected = reply()
        rejected.isError = true
        let history = RoomOverviewHistory(room: room([stopped, streaming, rejected, reply()]))
        let stat = try #require(history.activity["alpha"])
        #expect(stat.replies == 1 && stat.inProgress == 1)
        #expect(stat.failures == 1 && stat.stops == 1 && stat.status == "进行中")
        let after = RoomOverviewHistory(room: room([stopped, rejected, reply()]))
        #expect(after.activity["alpha"]?.status == "回复 1 · 未完成 2")
        #expect(RoomOverviewHistory(room: room([stopped])).activity["alpha"]?.status == "停止 1 次")
    }

    @Test func missingDurationsDoNotTurnIntoZeroTotals() {
        let partial = RoomOverviewHistory(room: room([reply(duration: 2.4), reply()]))
        #expect(partial.activity["alpha"]?.status == "回复 2 条")
        let quick = RoomOverviewHistory(room: room([reply(duration: 0.15)]))
        #expect(quick.activity["alpha"]?.status == "回复 1 · 不足 1 秒")
        let timed = RoomOverviewHistory(room: room([reply(duration: 1.1), reply(duration: 3.1)]))
        #expect(timed.activity["alpha"]?.status == "回复 2 · 4 秒")
        #expect(RoomMemberActivity().status == "待命")
    }

    @Test func historyUsesFirstSpeakerOrderAndLastKnownModelPerMember() throws {
        var old = reply("b")
        old.resolvedModel = "old"
        old.resolvedReasoningEffort = "low"
        var last = reply("b")
        last.resolvedModel = "next"
        let history = RoomOverviewHistory(room: room([old, reply("a"), last, reply("b")]))
        #expect(history.speakerIDs == ["b", "a"])
        let b = try #require(history.activity["b"])
        #expect(b.lastModel == "next" && b.lastEffort == nil && b.replies == 3)
    }

    @Test func sourceAndArtifactPathsAreDeduplicatedWithoutLosingAttribution() {
        func file(_ path: String, _ size: Int64) -> FileCardItem {
            FileCardItem(fileName: (path as NSString).lastPathComponent, relativePath: path, sizeBytes: size)
        }
        var input = ChatMessage(senderType: .system, senderName: "系统", content: "")
        input.fileCards = [file("资料/样表.csv", 6), file("资料/样表.csv", 7)]
        var first = reply()
        first.fileCards = [file("档案/a.txt", 2), file("档案/b.txt", 3)]
        var last = reply("b")
        last.fileCards = [file("档案/a.txt", 5), file("目录/c.txt", 1)]
        let history = RoomOverviewHistory(room: room([input, first, last]))
        #expect(history.sources.count == 1 && history.sources.first?.sizeBytes == 6)
        let output = history.artifacts(including: ["资料/样表.csv", "档案/a.txt", "d.txt", "d.txt"])
        #expect(output.map(\.fileName) == ["a.txt", "c.txt", "b.txt", "d.txt"])
        #expect(output[0].authorName == "b" && output[0].sizeBytes == 5 && output[3].authorName == nil)
        #expect(history.artifacts(including: []).count == 3)
    }

    @Test func unknownOrOutputOnlyUsageDoesNotInventACachePercentage() throws {
        let id = UUID()
        let summary = RoomOverviewUsage(roomID: id, entries: [
            entry(id, input: 0, output: 7),
            entry(id, input: 20, output: 80, reported: false),
            entry(UUID(), input: 300, output: 300)
        ])
        let totals = try #require(summary.members["alpha"])
        #expect(totals.tokens == 7 && totals.hitRate == nil && totals.unreported == 1)
    }

    @Test func mixedUsageFollowsTheDashboardDefinitionAndBounds() throws {
        let id = UUID()
        let a = [entry(id, input: 90, cache: 50, output: 12), entry(id, input: 10, cache: 3, output: 3)]
        let aggregate = RoomOverviewUsage(roomID: id, entries: a + [entry(id, "b", input: 10, cache: 40, output: 2)])
        let one = try #require(aggregate.members["alpha"])
        #expect(one.tokens == UsageMetrics(entries: a).totalTokens)
        #expect(one.hitRate == UsageMetrics(entries: a).cacheHitRate && aggregate.members["b"]?.hitRate == 1)
    }

    @MainActor private func withStore(
        _ test: (OrchestratorStore, WorkspaceManager) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cc-overview-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = WorkspaceManager(rootOverride: root)
        let store = OrchestratorStore(workspace: workspace, skipAutomaticDiscovery: true)
        for _ in 0..<800 where store.isLoadingData { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!store.isLoadingData)
        try await test(store, workspace)
        #expect(await store.prepareToQuit().isEmpty)
    }

    @Test @MainActor func updatesToOtherRoomsAndTitleChangesReuseTheIndex() async throws {
        try await withStore { store, _ in
            let one = room([reply()])
            store.rooms = [one, room([])]
            store.selectRoom(one.id)
            let cached = store.overviewHistory(in: one)
            #expect(store.currentRoomContextMetrics.activeMessageCount == 1)
            store.rooms[1].messages.append(reply())
            store.rooms[0].title = "标题调整"
            let fresh = store.overviewHistory(in: store.rooms[0])
            #expect(cached === fresh)
            store.rooms[0].compressedUpToCount = 1
            #expect(store.currentRoomContextMetrics.activeMessageCount == 0)
            #expect(store.overviewHistory(in: store.rooms[0]) === cached)
        }
    }

    @Test @MainActor func sameLengthMutationInvalidatesBothViewsAndStaleSnapshotsStayIsolated() async throws {
        try await withStore { store, _ in
            let one = room([reply()])
            store.rooms = [one]
            store.selectRoom(one.id)
            let before = store.overviewHistory(in: one)
            #expect(store.currentRoomContextMetrics.activeMessageCount == 1)
            store.rooms[0].messages[0].isError = true
            let failed = store.overviewHistory(in: store.rooms[0])
            #expect(before !== failed && store.currentRoomContextMetrics.activeMessageCount == 0)
            #expect(failed.activity["alpha"]?.failures == 1)
            let stale = store.overviewHistory(in: one)
            #expect(stale.activity["alpha"]?.replies == 1)
            #expect(store.overviewHistory(in: store.rooms[0]) === failed)
        }
    }

    @Test @MainActor func independentContextAndInspectionCachesSurviveSwitchesAndDeletion() async throws {
        try await withStore { store, _ in
            let one = room([reply()])
            let two = room([reply("b")])
            store.rooms = [one, two]
            store.selectRoom(one.id)
            #expect(store.currentRoomContextMetrics.activeMessageCount == 1)
            let b = store.overviewHistory(in: two)
            store.rooms[1].messages[0].wasStopped = true
            let changed = store.overviewHistory(in: store.rooms[1])
            #expect(b !== changed && changed.activity["b"]?.stops == 1)
            #expect(store.currentRoomContextMetrics.activeMessageCount == 1)
            store.rooms.removeLast()
            #expect(store.overviewHistoryCache == nil)
        }
    }

    @Test @MainActor func ledgerReplacementAndClearingCannotLeaveStaleCounts() async throws {
        try await withStore { store, _ in
            let one = room([])
            store.rooms = [one]
            store.usageEntries = [entry(one.id, input: 15, output: 5)]
            let summary = store.overviewUsage(in: one.id)
            #expect(summary.members["alpha"]?.tokens == 20)
            #expect(store.overviewUsage(in: one.id) === summary)
            store.usageEntries[0].usage.inputTokens = 25
            let updated = store.overviewUsage(in: one.id)
            #expect(updated !== summary && updated.members["alpha"]?.tokens == 30)
            store.usageEntries.removeAll()
            #expect(store.overviewUsage(in: one.id).members.isEmpty)
        }
    }

    @Test @MainActor func workspaceOverviewReadsTheInjectedRoomAndItsOwnBrief() async throws {
        try await withStore { store, workspace in
            let one = room([])
            store.rooms = [one]
            let dir = await workspace.ensureRoomReady(for: one, agents: [])
            let name = "仅供测试.txt"
            try Data("样例".utf8).write(to: dir.appendingPathComponent(name))
            _ = await workspace.saveWorkspaceBriefAsync("隔离资料简报", in: one, replacing: nil)
            let view = await store.overviewWorkspace(in: one)
            #expect(view.files.contains(name) && view.brief?.contains("隔离资料简报") == true)
            let related = await store.overviewRelatedRooms(to: one.id)
            #expect(related.isEmpty)
        }
    }
}
