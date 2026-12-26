import CryptoKit
import Foundation

struct CompressionResume: Codable, Equatable, Sendable {
    let agentID: String
    let completed: Int
    let signature: Data
    let brief: String
}

public struct CompressionPreview: Equatable, Sendable {
    let roomID: UUID
    let signature: Data
    let revision: Int
    public let agent: String
    public let messages: Int
    public let total: Int
    public let reused: Int
    public let inputTokens: Int
    public let referenceCost: String
    public var remaining: Int { total - reused }
}

/// Prepare immutable batches away from the UI. A checkpoint is reusable only for an exact prefix.
struct CompressionPlan: Sendable {
    struct Batch: Sendable {
        let body: String
        let signature: Data
    }
    let preview: CompressionPreview
    let end: Int
    let previous: String?
    let initialBrief: String
    let fileList: String
    let batches: [Batch]

    static func build(room: TaskRoom, agent: AgentConfig, previous: String?, files: [String],
                      revision: Int) -> CompressionPlan {
        let verified = previous.map { SHA256.hash(data: Data($0.utf8)).description } == room.verifiedCompressionBrief
            && previous != nil
        let start = min(max(0, verified ? room.verifiedCompressionThrough ?? 0 : 0), room.messages.count)
        let end = room.messages[start...].firstIndex { $0.isStreaming || $0.awaitingDispatch == true } ?? room.messages.endIndex
        let messages = room.messages[start..<end].filter(\.canIncludeInContext)
        let fileList = files.prefix(25).joined(separator: ", ")
        // Exclude credentials. A member edit also invalidates the room's stored resume point.
        let components = ["compression-v1", room.id.uuidString, String(start), previous ?? "", fileList,
                          agent.id, agent.driver.rawValue, agent.modelId, agent.reasoningEffort ?? "",
                          agent.apiBaseURL, agent.customCommandTemplate, agent.binaryPath, String(agent.customJSONEvents == true)]
        var hash = SHA256()
        for component in components {
            hash.update(data: Data("\(component.utf8.count):".utf8))
            hash.update(data: Data(component.utf8))
        }
        var signature = Data(hash.finalize())
        var parts = ContextCompressionBatches(messages: messages)
        var batches: [Batch] = []
        var reused = 0
        var initial = previous ?? ""
        while let part = parts.next() {
            signature = Data(SHA256.hash(data: signature + Data(part.utf8)))
            batches.append(Batch(body: part, signature: signature))
            if let point = room.compressionResume, point.agentID == agent.id, point.completed == batches.count,
               point.signature == signature, !point.brief.isEmpty, point.brief.count <= 1600 {
                reused = point.completed
                initial = point.brief
            }
        }
        let tokens = batches.dropFirst(reused).reduce(0) { $0 + OrchestratorStore.estimateTokens(in: $1.body) }
        let estimate = UsageMetrics.compressionInputEstimate(agent: agent, tokens: tokens)
        let preview = CompressionPreview(roomID: room.id, signature: signature, revision: revision, agent: agent.name,
                                         messages: messages.count, total: batches.count, reused: reused,
                                         inputTokens: tokens, referenceCost: estimate)
        return CompressionPlan(preview: preview, end: end, previous: previous,
                               initialBrief: initial, fileList: fileList, batches: batches)
    }
}

extension OrchestratorStore {
    func compressionPlan(for room: TaskRoom, agent: AgentConfig) async -> CompressionPlan {
        let revision = configurationRevisions[agent.id, default: 0]
        let previous = await workspace.readWorkspaceBriefAsync(in: room, limit: nil)
        let files = await workspace.listVisibleFilesAsync(in: room)
        return await Task.detached(priority: .userInitiated) {
            CompressionPlan.build(room: room, agent: agent, previous: previous, files: files, revision: revision)
        }.value
    }

    public func previewCompression() async -> CompressionPreview? {
        guard canModifyData, !anyAgentBusyInCurrentRoom, let room = currentRoom,
              let agent = activeOrchestrator else { return nil }
        let plan = await compressionPlan(for: room, agent: agent)
        guard currentRoom?.id == room.id, activeOrchestrator == agent, !anyAgentBusyInCurrentRoom else { return nil }
        return plan.preview
    }
}
