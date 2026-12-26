import Foundation

/// A room's historical receipts are independent of the active model and of the
/// subset of the conversation currently used for context. Keep only aggregate
/// values and file-card metadata. Do not keep message bodies or the entire ledger.
public struct RoomMemberActivity: Sendable {
    public private(set) var replies = 0
    public private(set) var failures = 0
    public private(set) var stops = 0
    public private(set) var inProgress = 0
    public private(set) var observedSeconds: Double?
    public private(set) var timedCount = 0
    public private(set) var lastSender: String?
    public private(set) var lastModel: String?
    public private(set) var lastEffort: String?

    public init() {}

    mutating func record(_ message: ChatMessage) {
        lastSender = message.senderName
        if let model = message.resolvedModel, !model.isEmpty {
            lastModel = model
            lastEffort = message.resolvedReasoningEffort
        }
        if message.wasStopped == true { stops += 1 }
        else if message.isError { failures += 1 }
        else if message.isStreaming || message.awaitingDispatch == true {
            inProgress += 1
            return
        } else { replies += 1 }
        if let seconds = message.durationSeconds, seconds.isFinite, seconds >= 0 {
            observedSeconds = (observedSeconds ?? 0) + seconds
            timedCount += 1
        }
    }

    public var status: String {
        if inProgress > 0 { return "进行中" }
        if replies == 0 && stops == 0 && failures == 0 { return "待命" }
        if failures > 0 && replies == 0 && stops == 0 { return "失败 \(failures) 次" }
        if stops > 0 && replies == 0 && failures == 0 { return "停止 \(stops) 次" }
        if stops + failures > 0 { return "回复 \(replies) · 未完成 \(stops + failures)" }
        guard let seconds = observedSeconds, timedCount == replies else { return "回复 \(replies) 条" }
        let duration = seconds < 1 ? "不足 1 秒" : String(format: "%.0f 秒", seconds)
        return "回复 \(replies) · \(duration)"
    }

    public var detail: String {
        var lines = ["回复 \(replies) 条，失败 \(failures) 次，停止 \(stops) 次，进行中 \(inProgress) 次"]
        if let seconds = observedSeconds {
            lines.append(String(format: "记录到 %d 次耗时，共 %.1f 秒", timedCount, seconds))
        }
        if let lastModel {
            let effort = lastEffort.flatMap { $0.isEmpty ? nil : $0 }
            lines.append("上次请求使用 " + [lastModel, effort].compactMap { $0 }.joined(separator: " · "))
        }
        return lines.joined(separator: "\n")
    }
}

public struct RoomTokenTotals: Sendable {
    public private(set) var tokens = 0
    public private(set) var unreported = 0
    private var input = 0
    private var cached = 0

    public var hitRate: Double? {
        guard input > 0 else { return nil }
        return min(1, max(0, Double(cached) / Double(input)))
    }

    mutating func record(_ entry: UsageLedgerEntry) {
        guard entry.usageReported != false else {
            unreported += 1
            return
        }
        tokens += entry.usage.processingTokens
        input += entry.usage.inputTokens
        cached += entry.usage.cacheReadTokens
    }
}

public struct RoomArtifact: Identifiable, Sendable {
    public var id: String { relativePath }
    public var fileName: String { (relativePath as NSString).lastPathComponent }
    public let relativePath: String
    public let authorName: String?
    public let sizeBytes: Int64?
}

/// One immutable index per selected room. The order of participants follows
/// their first appearance. The most recent author wins for each deliverable.
public final class RoomOverviewHistory: Sendable {
    public let roomID: UUID
    public let speakerIDs: [String]
    public let activity: [String: RoomMemberActivity]
    public let sources: [FileCardItem]
    private let outputs: [RoomArtifact]
    private let trackedPaths: Set<String>

    init(room: TaskRoom) {
        roomID = room.id
        var ids: [String] = []
        var stats: [String: RoomMemberActivity] = [:]
        var inputs: [FileCardItem] = []
        var sourcePaths: Set<String> = []
        var deliveries: [(name: String, files: [FileCardItem])] = []
        for row in room.messages {
            switch row.senderType {
            case .agent:
                if let id = row.agentId {
                    if stats[id] == nil { ids.append(id) }
                    stats[id, default: RoomMemberActivity()].record(row)
                }
                if !row.fileCards.isEmpty { deliveries.append((row.senderName, row.fileCards)) }
            case .system:
                for file in row.fileCards where sourcePaths.insert(file.relativePath).inserted {
                    inputs.append(file)
                }
            default: break
            }
        }
        var results: [RoomArtifact] = []
        var resultPaths: Set<String> = []
        for delivery in deliveries.reversed() {
            for file in delivery.files where resultPaths.insert(file.relativePath).inserted {
                results.append(RoomArtifact(relativePath: file.relativePath, authorName: delivery.name, sizeBytes: file.sizeBytes))
            }
        }
        speakerIDs = ids
        activity = stats
        sources = inputs
        outputs = results
        trackedPaths = sourcePaths.union(resultPaths)
    }

    public func artifacts(including visible: [String]) -> [RoomArtifact] {
        guard !visible.isEmpty else { return outputs }
        var known = trackedPaths
        var all = outputs
        for path in visible where known.insert(path).inserted {
            all.append(RoomArtifact(relativePath: path, authorName: nil, sizeBytes: nil))
        }
        return all
    }
}

public final class RoomOverviewUsage: Sendable {
    public let roomID: UUID
    public let members: [String: RoomTokenTotals]

    init(roomID: UUID, entries: [UsageLedgerEntry]) {
        self.roomID = roomID
        var members: [String: RoomTokenTotals] = [:]
        for entry in entries where entry.roomId == roomID {
            members[entry.agentId, default: RoomTokenTotals()].record(entry)
        }
        self.members = members
    }
}

extension OrchestratorStore {
    /// No body or ledger scans on animation, transient status or catalog changes.
    public func overviewHistory(in room: TaskRoom) -> RoomOverviewHistory {
        guard let stored = rooms.first(where: { $0.id == room.id }),
              Self.hasSameMessages(stored.messages, room.messages) else {
            // A departing view may still render its previous snapshot during a transition.
            return RoomOverviewHistory(room: room)
        }
        if let cached = overviewHistoryCache, cached.roomID == room.id { return cached }
        let history = RoomOverviewHistory(room: room)
        overviewHistoryCache = history
        return history
    }

    public func overviewUsage(in roomID: UUID) -> RoomOverviewUsage {
        if let cached = overviewUsageCache, cached.roomID == roomID { return cached }
        let summary = RoomOverviewUsage(roomID: roomID, entries: usageEntries)
        overviewUsageCache = summary
        return summary
    }

    public func overviewWorkspace(in room: TaskRoom) async -> (brief: String?, files: [String]) {
        let brief = await workspace.readWorkspaceBriefAsync(in: room, limit: 1_200)
        guard !Task.isCancelled else { return (nil, []) }
        return (brief, await workspace.listVisibleFilesAsync(in: room))
    }

    public func overviewRelatedRooms(to id: UUID) async -> [(UUID, GalaxyNodeKind)] {
        await galaxy.relatedRoomsAsync(to: id)
    }
}
