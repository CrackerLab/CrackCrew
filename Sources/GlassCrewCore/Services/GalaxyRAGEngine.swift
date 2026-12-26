import Foundation

/// Combines:
/// 1. SQLite3 FTS5 BM25 (with Apple NLTokenizer Chinese+English word segmentation)
/// 2. 128-d L2-normalized semantic vectors + Accelerate vDSP SIMD cosine similarity
/// 3. Reciprocal Rank Fusion (RRF)
/// 4. Incremental LightRAG-style entity/topic graph + HippoRAG 2 Personalized PageRank (PPR) multi-hop recall
/// 5. Hierarchical community clustering + precomputed spiral galaxy layout for 50,000+ star scalability
public final class GalaxyRAGEngine: Sendable {
    public static let shared = GalaxyRAGEngine()

    static func roomNodeID(_ roomID: UUID) -> String { "room-\(roomID.uuidString)" }

    private let preparer: GalaxyPreparer
    private let indexStore: GalaxyIndexStore

    public convenience init() {
        self.init(workspace: .shared)
    }

    init(workspace: WorkspaceManager) {
        preparer = GalaxyPreparer(workspace: workspace)
        indexStore = GalaxyIndexStore(dbURL: workspace.rootURL.appendingPathComponent("galaxy.db"))
    }

    public func currentSnapshotAsync() async -> GalaxySnapshot {
        await indexStore.currentSnapshot()
    }

    public func relatedRoomsAsync(to roomID: UUID, limit: Int = 5) async -> [(UUID, GalaxyNodeKind)] {
        await indexStore.relatedRooms(to: roomID, limit: limit)
    }

    /// Incrementally re-indexes ~/GlassCrew/MEMORY.md, ~/GlassCrew/Skills/, and all TaskRooms & workspace docs.
    func rebuildIndexAsync(rooms: [TaskRoom], changedRoomIDs: Set<UUID>? = nil,
                           invalidatedPaths: Set<String> = [], forceFileRefresh: Bool = false) async -> GalaxySnapshot {
        let graph = await preparer.prepareGraph(rooms: rooms, changedRoomIDs: changedRoomIDs,
                                                invalidatedPaths: invalidatedPaths, forceFileRefresh: forceFileRefresh)
        return await indexStore.publish(graph)
    }

    /// Hybrid Search: SQLite FTS5 BM25 + vDSP Cosine Vector + RRF + 2-hop Personalized PageRank diffusion.
    public func searchAsync(query: String, limit: Int = 10, excludingRoomId: String? = nil) async -> [GalaxySearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return await indexStore.search(query: trimmed, limit: limit, excludingRoomId: excludingRoomId)
    }

    /// Global search remains a local UI operation. Automatic recall always requires an allowlist.
    public func recallContextBlockAsync(for query: String, currentRoomId: UUID,
                                        allowedRoomIDs: Set<UUID> = []) async -> String? {
        let permitted = Set(allowedRoomIDs.subtracting([currentRoomId]).map(\.uuidString))
        guard !permitted.isEmpty else { return nil }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return nil }
        let hits = await indexStore.search(query: trimmed, limit: 4, excludingRoomId: currentRoomId.uuidString,
                                           allowedRoomIDs: permitted)
        let useful = hits.filter {
            guard let id = $0.node.roomId, permitted.contains(id) else { return false }
            return $0.score >= 0.014 && ($0.node.kind == .task || $0.node.kind == .doc)
        }.prefix(3)
        guard !useful.isEmpty else { return nil }
        let lines = useful.map { hit in
            // The local filePath is for user navigation only.
            "- [\(hit.node.kind.displayName)·\(hit.matchSource)] \(hit.node.title)：\(String(hit.node.summary.prefix(140)))"
        }
        return lines.joined(separator: "\n")
    }
}
