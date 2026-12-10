import Foundation
import SQLite3
import NaturalLanguage
import Accelerate

// MARK: - Galaxy Knowledge Graph & RAG Data Types

enum GalaxyNodeKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case memory
    case task
    case doc
    case skill

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .memory: return "长期记忆"
        case .task: return "任务群"
        case .doc: return "工作文档"
        case .skill: return "共享 Skill"
        }
    }

    var briefDescription: String {
        switch self {
        case .memory: return "全局偏好与 MEMORY.md"
        case .task: return "历史任务与对话主星"
        case .doc: return "任务目录产出的文档与代码"
        case .skill: return "已装配的共享技能"
        }
    }

    var accent: AgentAccent {
        switch self {
        case .memory: return .cyan      // Apple Blue
        case .task: return .emerald     // Apple Green
        case .doc: return .indigo       // Apple Indigo
        case .skill: return .amber      // Apple Orange
        }
    }
}

struct GalaxyNode: Identifiable, Hashable, Sendable {
    let id: String
    let kind: GalaxyNodeKind
    let title: String
    let summary: String
    let roomId: String?
    let filePath: String?
    let clusterId: String
    let clusterLabel: String
    let posX: Double
    let posY: Double
    let importance: Double
    let updatedAt: Date
    let degree: Int
}

struct GalaxyEdge: Hashable, Sendable {
    let sourceId: String
    let targetId: String
    let weight: Double
    let relation: String
}

struct GalaxyCluster: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let colorIndex: Int
    let centerX: Double
    let centerY: Double
    let radius: Double
    let nodeCount: Int
}

struct GalaxySearchHit: Identifiable, Hashable, Sendable {
    var id: String { node.id }
    let node: GalaxyNode
    let score: Double
    let matchSource: String // e.g. "混合检索" / "图谱关联"
}

struct GalaxySnapshot: Sendable {
    let nodes: [GalaxyNode]
    let edges: [GalaxyEdge]
    let clusters: [GalaxyCluster]
    let indexedAt: Date
}

// MARK: - Spatial Quadtree for 120fps Viewport Culling (10,000+ Nodes)

final class GalaxyQuadtree: Sendable {
    struct Rect: Sendable {
        let minX: Double, minY: Double, maxX: Double, maxY: Double

        func contains(x: Double, y: Double) -> Bool {
            x >= minX && x <= maxX && y >= minY && y <= maxY
        }

        func intersects(_ other: Rect) -> Bool {
            !(other.minX > maxX || other.maxX < minX || other.minY > maxY || other.maxY < minY)
        }
    }

    private let bounds: Rect
    private let items: [GalaxyNode]
    private let children: [GalaxyQuadtree]
    private let isOverflowLeaf: Bool

    convenience init(bounds: Rect, capacity: Int = 24, nodes: [GalaxyNode]) {
        let indices = nodes.indices.filter { bounds.contains(x: nodes[$0].posX, y: nodes[$0].posY) }
        self.init(bounds: bounds, capacity: max(1, capacity), nodes: nodes, indices: indices, depth: 0)
    }

    private init(bounds: Rect, capacity: Int, nodes: [GalaxyNode], indices: [Int], depth: Int) {
        self.bounds = bounds
        if indices.count <= capacity {
            items = indices.map { nodes[$0] }
            children = []
            isOverflowLeaf = false
            return
        }

        let midX = (bounds.minX + bounds.maxX) * 0.5
        let midY = (bounds.minY + bounds.maxY) * 0.5
        let first = nodes[indices[0]]
        let coincident = indices.dropFirst().allSatisfy { nodes[$0].posX == first.posX && nodes[$0].posY == first.posY }
        if coincident || depth >= 64 {
            // A finite leaf also handles coincident stars and coordinates at floating-point precision.
            items = indices.map { nodes[$0] }.sorted { $0.importance > $1.importance }
            children = []
            isOverflowLeaf = true
            return
        }

        let quadrants = [
            Rect(minX: bounds.minX, minY: bounds.minY, maxX: midX, maxY: midY),
            Rect(minX: midX, minY: bounds.minY, maxX: bounds.maxX, maxY: midY),
            Rect(minX: bounds.minX, minY: midY, maxX: midX, maxY: bounds.maxY),
            Rect(minX: midX, minY: midY, maxX: bounds.maxX, maxY: bounds.maxY)
        ]
        var buckets = Array(repeating: [Int](), count: quadrants.count)
        for index in indices {
            let node = nodes[index]
            let x = node.posX <= midX ? 0 : 1
            let y = node.posY <= midY ? 0 : 2
            buckets[x + y].append(index)
        }
        items = []
        isOverflowLeaf = false
        children = zip(quadrants, buckets).compactMap { quadrant, bucket in
            guard !bucket.isEmpty else { return nil }
            return GalaxyQuadtree(bounds: quadrant, capacity: capacity, nodes: nodes, indices: bucket, depth: depth + 1)
        }
    }

    func query(in range: Rect, limit: Int = 260) -> [GalaxyNode] {
        guard limit > 0 else { return [] }
        var found: [GalaxyNode] = []
        found.reserveCapacity(min(limit, 128))
        queryRecursive(in: range, into: &found, limit: min(limit, Int.max / 2) * 2)
        if found.count > limit {
            found.sort { $0.importance > $1.importance }
            return Array(found.prefix(limit))
        }
        return found
    }

    private func queryRecursive(in range: Rect, into out: inout [GalaxyNode], limit: Int) {
        guard bounds.intersects(range), out.count < limit else { return }
        if children.isEmpty {
            for item in items where range.contains(x: item.posX, y: item.posY) {
                out.append(item)
                if isOverflowLeaf, out.count >= limit { break }
            }
        } else {
            for child in children {
                child.queryRecursive(in: range, into: &out, limit: limit)
            }
        }
    }
}

struct GalaxyEdgeIndex: Sendable {
    private let edges: [GalaxyEdge]
    private let outgoing: [String: [Int]]
    private let incoming: [String: [Int]]

    init(edges: [GalaxyEdge]) {
        self.edges = edges
        var outgoing: [String: [Int]] = [:]
        var incoming: [String: [Int]] = [:]
        for (index, edge) in edges.enumerated() {
            outgoing[edge.sourceId, default: []].append(index)
            incoming[edge.targetId, default: []].append(index)
        }
        self.outgoing = outgoing
        self.incoming = incoming
    }

    func visible(_ ids: Set<String>) -> [GalaxyEdge] {
        var indices: [Int] = []
        for id in ids {
            for index in outgoing[id, default: []] where ids.contains(edges[index].targetId) {
                indices.append(index)
            }
        }
        return indices.sorted().map { edges[$0] }
    }

    func incident(to id: String) -> [GalaxyEdge] {
        (outgoing[id, default: []] + incoming[id, default: []]).sorted().map { edges[$0] }
    }
}

// MARK: - Production Local Hybrid RAG + Multi-Hop PPR Engine (Single-File SQLite)

/// Combines:
/// 1. SQLite3 FTS5 BM25 (with Apple NLTokenizer Chinese+English word segmentation)
/// 2. 128-d L2-normalized semantic vectors + Accelerate vDSP SIMD cosine similarity
/// 3. Reciprocal Rank Fusion (RRF)
/// 4. Incremental LightRAG-style entity/topic graph + HippoRAG 2 Personalized PageRank (PPR) multi-hop recall
/// 5. Hierarchical community clustering + precomputed spiral galaxy layout for 50,000+ star scalability
final class GalaxyRAGEngine: @unchecked Sendable {
    static let shared = GalaxyRAGEngine()

    static func roomNodeID(_ roomID: UUID) -> String { "room-\(roomID.uuidString)" }

    private let dbURL: URL
    private let workspace: WorkspaceManager
    private let queue = DispatchQueue(label: "com.cracker.glasscrew.galaxy-rag", qos: .utility)
    private let preparationQueue = DispatchQueue(label: "com.cracker.glasscrew.galaxy-preparation", qos: .utility)
    private var connection: LocalSQLite?
    private var db: OpaquePointer? { connection?.handle }
    private var publishedRows: [String: PreparedRow]?
    private var indexedRooms: [UUID: [RawDraftNode]] = [:]
    private var indexedMemory: (String, [RawDraftNode])?
    private var semanticCache: SemanticCache?
    private var indexedSkills: [String: (Date, RawDraftNode)] = [:]
    private var cachedNodeById: [String: GalaxyNode] = [:]

    private let vectorDim = 128
    private var cachedSnapshot: GalaxySnapshot = GalaxySnapshot(nodes: [], edges: [], clusters: [], indexedAt: .distantPast)
    private var cachedVectors: [String: [Float]] = [:]
    private var cachedAdjacency: [String: [(String, Double)]] = [:]

    init(workspace: WorkspaceManager = .shared) {
        self.workspace = workspace
        dbURL = workspace.rootURL.appendingPathComponent("galaxy.db")
        queue.async { [self] in
            openAndBootstrapDatabase()
            loadCacheFromDB()
        }
    }

    // MARK: - Public Async API

    func currentSnapshotAsync() async -> GalaxySnapshot {
        await withCheckedContinuation { cont in
            queue.async { [self] in
                cont.resume(returning: cachedSnapshot)
            }
        }
    }

    func relatedRoomsAsync(to roomID: UUID, limit: Int = 5) async -> [(UUID, GalaxyNodeKind)] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                var seen: Set<UUID> = [roomID]
                var related: [(UUID, GalaxyNodeKind)] = []
                for (id, _) in cachedAdjacency[Self.roomNodeID(roomID)] ?? [] {
                    guard related.count < limit else { break }
                    guard let node = cachedNodeById[id], let value = node.roomId,
                          let otherRoom = UUID(uuidString: value), seen.insert(otherRoom).inserted else { continue }
                    related.append((otherRoom, node.kind))
                }
                continuation.resume(returning: related)
            }
        }
    }

    /// Incrementally re-indexes ~/GlassCrew/MEMORY.md, ~/GlassCrew/Skills/, and all TaskRooms & workspace docs.
    func rebuildIndexAsync(rooms: [TaskRoom], changedRoomIDs: Set<UUID>? = nil,
                           invalidatedPaths: Set<String> = [], forceFileRefresh: Bool = false) async -> GalaxySnapshot {
        await withCheckedContinuation { cont in
            preparationQueue.async { [self] in
                let prepared = prepareGraph(rooms: rooms, changedRoomIDs: changedRoomIDs,
                                            invalidatedPaths: invalidatedPaths, forceFileRefresh: forceFileRefresh)
                queue.async { [self] in
                    if connection == nil { openAndBootstrapDatabase() }
                    do {
                        try publish(prepared)
                    } catch {
                        NSLog("CrackCrew galaxy index transaction failed: %@", error.localizedDescription)
                    }
                    cont.resume(returning: cachedSnapshot)
                }
            }
        }
    }

    /// Hybrid Search: SQLite FTS5 BM25 + vDSP Cosine Vector + RRF + 2-hop Personalized PageRank diffusion.
    func searchAsync(query: String, limit: Int = 10, excludingRoomId: String? = nil) async -> [GalaxySearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return await withCheckedContinuation { cont in
            queue.async { [self] in
                let hits = performHybridPPRSearch(query: trimmed, limit: limit, excludingRoomId: excludingRoomId)
                cont.resume(returning: hits)
            }
        }
    }

    /// Automatic orchestrator RAG recall: returns concise historical cross-task bullets (nil if no high-confidence match).
    func recallContextBlockAsync(for query: String, currentRoomId: UUID) async -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return nil }
        let hits = await searchAsync(query: trimmed, limit: 4, excludingRoomId: currentRoomId.uuidString)
        // Filter out weak noise and global memory (already injected separately)
        let useful = hits.filter { $0.score >= 0.014 && $0.node.kind != .memory }.prefix(3)
        guard !useful.isEmpty else { return nil }
        let lines = useful.map { hit in
            let tag = hit.node.kind.displayName
            let pathHint = hit.node.filePath.map { "（路径：\($0)）" } ?? ""
            return "- [\(tag)·\(hit.matchSource)] \(hit.node.title)\(pathHint)：\(String(hit.node.summary.prefix(140)))"
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - SQLite Bootstrap

    private func openAndBootstrapDatabase() {
        connection = try? LocalSQLite(url: dbURL)
        guard connection != nil else { return }

        execSQL("PRAGMA journal_mode=WAL;")
        execSQL("PRAGMA synchronous=NORMAL;")

        execSQL("""
        CREATE TABLE IF NOT EXISTS nodes (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            title TEXT NOT NULL,
            summary TEXT NOT NULL,
            body TEXT NOT NULL,
            room_id TEXT,
            file_path TEXT,
            cluster_id TEXT NOT NULL,
            cluster_label TEXT NOT NULL,
            pos_x REAL NOT NULL,
            pos_y REAL NOT NULL,
            importance REAL NOT NULL,
            updated_at REAL NOT NULL,
            embedding BLOB
        );
        """)

        execSQL("""
        CREATE VIRTUAL TABLE IF NOT EXISTS nodes_fts USING fts5(
            id UNINDEXED,
            title,
            summary,
            tokens,
            tokenize='unicode61'
        );
        """)

        execSQL("""
        CREATE TABLE IF NOT EXISTS edges (
            source_id TEXT NOT NULL,
            target_id TEXT NOT NULL,
            weight REAL NOT NULL,
            relation TEXT NOT NULL,
            PRIMARY KEY (source_id, target_id)
        );
        """)

        execSQL("""
        CREATE TABLE IF NOT EXISTS clusters (
            id TEXT PRIMARY KEY,
            label TEXT NOT NULL,
            color_index INTEGER NOT NULL,
            center_x REAL NOT NULL,
            center_y REAL NOT NULL,
            radius REAL NOT NULL,
            node_count INTEGER NOT NULL
        );
        """)
    }

    @discardableResult
    private func execSQL(_ sql: String) -> Bool {
        guard let db else { return false }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    // MARK: - Ingestion, Incremental Graph & Community Clustering

    private struct RawDraftNode: Equatable {
        let id: String
        let kind: GalaxyNodeKind
        let title: String
        let summary: String
        let body: String
        let roomId: String?
        let filePath: String?
        let updatedAt: Date
        let tokens: [String]
        let vector: [Float]
        var clusterId: String = "c-general"
        var clusterLabel: String = "核心记忆"
        var importance: Double = 1.0
    }

    private struct PreparedRow: Equatable {
        let draft: RawDraftNode
        let node: GalaxyNode
    }

    private struct SemanticCache {
        let ids: [String]
        var sourceTokens: [[String]]
        var vectors: [[Float]]
        var keywords: [[String]]
        var postings: [String: [Int]]
        var neighbors: [[(Int, Double)]]
    }

    private struct EdgeKey: Hashable {
        let first: String
        let second: String
    }

    private struct PreparedGraph {
        let rows: [PreparedRow]
        let edges: [GalaxyEdge]
        let clusters: [GalaxyCluster]
    }

    private func prepareGraph(rooms: [TaskRoom], changedRoomIDs: Set<UUID>?,
                              invalidatedPaths: Set<String>, forceFileRefresh: Bool) -> PreparedGraph {
        let ws = workspace
        let fm = FileManager.default
        let changedPaths = Set(invalidatedPaths.compactMap {
            WorkspaceManager.relativePath(of: URL(fileURLWithPath: $0), inside: ws.rootURL)
        })
        var drafts: [RawDraftNode] = []

        // 1. Index Global Long-Term Memory (split by markdown headings / bullets into semantic memory stars)
        let memoryText = ws.readGlobalMemory()
        if let indexedMemory, indexedMemory.0 == memoryText {
            drafts.append(contentsOf: indexedMemory.1)
        } else {
            var memoryNodes: [RawDraftNode] = []
            let memorySections = splitMemoryIntoUnits(memoryText)
            for (idx, sec) in memorySections.enumerated() {
                let full = "\(sec.title)\n\(sec.body)"
                let toks = extractTokens(full)
                memoryNodes.append(RawDraftNode(
                    id: "mem-\(idx)",
                    kind: .memory,
                    title: sec.title,
                    summary: String(sec.body.prefix(180)),
                    body: sec.body,
                    roomId: nil,
                    filePath: ws.globalMemoryURL.path,
                    updatedAt: Date(),
                    tokens: toks,
                    vector: computeSemanticVector(text: full, tokens: toks),
                    importance: 1.55
                ))
            }

            indexedMemory = (memoryText, memoryNodes)
            drafts.append(contentsOf: memoryNodes)
        }

        // 2. Index Shared Skills (~/GlassCrew/Skills/*/SKILL.md)
        let skillNames = ws.listSharedSkillNames()
        let currentSkillNames = Set(skillNames)
        indexedSkills = indexedSkills.filter { currentSkillNames.contains($0.key) }
        for skillName in skillNames {
            let skillURL = ws.sharedSkillsURL.appendingPathComponent(skillName).appendingPathComponent("SKILL.md")
            let modified = (try? fm.attributesOfItem(atPath: skillURL.path)[.modificationDate] as? Date) ?? .distantPast
            if !forceFileRefresh, !isInvalidated("Skills/\(skillName)/SKILL.md", by: changedPaths),
               let cached = indexedSkills[skillName], cached.0 == modified {
                drafts.append(cached.1)
                continue
            }
            let raw = (try? String(contentsOf: skillURL, encoding: .utf8)) ?? ""
            let desc = extractSkillDescription(from: raw) ?? "全员共享技能"
            let full = "\(skillName)\n\(desc)\n\(String(raw.prefix(1500)))"
            let toks = extractTokens(full)
            let node = RawDraftNode(
                id: "skill-\(skillName)",
                kind: .skill,
                title: skillName,
                summary: desc,
                body: String(raw.prefix(2500)),
                roomId: nil,
                filePath: skillURL.path,
                updatedAt: modified,
                tokens: toks,
                vector: computeSemanticVector(text: full, tokens: toks),
                importance: 1.35
            )
            indexedSkills[skillName] = (modified, node)
            drafts.append(node)
        }

        // 3. Index Task Rooms & Workspace Documents
        let readableExts: Set<String> = ["md", "txt", "json", "csv", "swift", "py", "ts", "js", "html", "yaml", "yml", "toml"]
        let ignoredFiles: Set<String> = ["AGENTS.md", "GEMINI.md", "CLAUDE.md", ".DS_Store"]

        let roomIDs = Set(rooms.map(\.id))
        indexedRooms = indexedRooms.filter { roomIDs.contains($0.key) }
        for room in rooms {
            if let changedRoomIDs, !changedRoomIDs.contains(room.id), let cached = indexedRooms[room.id] {
                drafts.append(contentsOf: cached)
                continue
            }
            let former = indexedRooms[room.id] ?? []
            let previousDocs = Dictionary(uniqueKeysWithValues: former.dropFirst().map { ($0.id, $0) })
            var roomDrafts: [RawDraftNode] = []
            let dir = ws.roomDirectory(for: room)
            let briefURL = dir.appendingPathComponent("notes/BRIEF.md")
            let briefText = (try? String(contentsOf: briefURL, encoding: .utf8)) ?? ""
            let msgDigest = room.messages.reversed().lazy
                .filter { $0.senderType != .system && !$0.isStreaming }
                .prefix(8).reversed()
                .map { "\($0.senderName): \(String($0.content.prefix(280)))" }
                .joined(separator: "\n")

            let roomBody = [briefText, msgDigest].filter { !$0.isEmpty }.joined(separator: "\n\n")
            let roomSummary: String = {
                if !briefText.isEmpty { return cleanOneLine(briefText, limit: 180) }
                if let last = room.messages.last(where: { $0.senderType != .system }) {
                    return cleanOneLine(last.content, limit: 180)
                }
                return "任务工作区（\(room.messages.count) 条记录）"
            }()

            let full = "\(room.title)\n\(roomBody)"
            let toks = extractTokens(full)
            let roomNodeId = Self.roomNodeID(room.id)
            roomDrafts.append(RawDraftNode(
                id: roomNodeId,
                kind: .task,
                title: room.title,
                summary: roomSummary,
                body: String(roomBody.prefix(4000)),
                roomId: room.id.uuidString,
                filePath: dir.path,
                updatedAt: room.updatedAt,
                tokens: toks,
                vector: computeSemanticVector(text: full, tokens: toks),
                importance: 1.30 + min(0.5, Double(room.messages.count) * 0.03)
            ))

            // Index files inside room folder
            if let enumerator = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) {
                for case let fileURL as URL in enumerator {
                    guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                          vals.isRegularFile == true else { continue }
                    let name = fileURL.lastPathComponent
                    if ignoredFiles.contains(name) { continue }
                    guard let rel = WorkspaceManager.relativePath(of: fileURL, inside: dir) else { continue }
                    let id = "doc-\(room.folderName)-\(rel)"
                    let date = vals.contentModificationDate ?? room.updatedAt
                    if !forceFileRefresh, !isInvalidated("Tasks/\(room.folderName)/\(rel)", by: changedPaths),
                       let cached = previousDocs[id], date == cached.updatedAt, former.first?.title == room.title {
                        roomDrafts.append(cached)
                        continue
                    }

                    let ext = fileURL.pathExtension.lowercased()
                    var contentText = ""
                    if readableExts.contains(ext), (vals.fileSize ?? 0) < 256_000 {
                        contentText = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
                    }
                    let summary = contentText.isEmpty ? "任务「\(room.title)」附件文件" : cleanOneLine(contentText, limit: 160)
                    let docFull = "\(name) \(room.title)\n\(String(contentText.prefix(2000)))"
                    let docToks = extractTokens(docFull)
                    roomDrafts.append(RawDraftNode(
                        id: id,
                        kind: .doc,
                        title: name,
                        summary: summary,
                        body: String(contentText.prefix(3500)),
                        roomId: room.id.uuidString,
                        filePath: fileURL.path,
                        updatedAt: date,
                        tokens: docToks,
                        vector: computeSemanticVector(text: docFull, tokens: docToks),
                        importance: name == "BRIEF.md" ? 1.25 : 0.95
                    ))
                }
            }
            indexedRooms[room.id] = roomDrafts
            drafts.append(contentsOf: roomDrafts)
        }

        // 4. Build Structural + Semantic Edges (LightRAG incremental edge construction)
        var edges: [GalaxyEdge] = []
        var edgeSet: Set<EdgeKey> = []
        func addEdge(_ a: String, _ b: String, weight: Double, relation: String) {
            guard a != b else { return }
            let key = a < b ? EdgeKey(first: a, second: b) : EdgeKey(first: b, second: a)
            if edgeSet.insert(key).inserted {
                edges.append(GalaxyEdge(sourceId: a, targetId: b, weight: weight, relation: relation))
            }
        }

        // 4a. Room <-> Doc structural edges
        for d in drafts where d.kind == .doc {
            if let rid = d.roomId {
                addEdge("room-\(rid)", d.id, weight: 0.92, relation: "产出文档")
            }
        }

        let semanticNeighbors = updateSemanticNeighbors(drafts)
        for (i, neighbors) in semanticNeighbors.enumerated() {
            for (j, similarity) in neighbors {
                addEdge(drafts[i].id, drafts[j].id, weight: similarity, relation: "语义关联")
            }
        }

        // 5. Hierarchical Community Clustering (Groups nodes into 4–16 Apple Maps Nebulae Clusters)
        var degreeMap: [String: Int] = [:]
        for e in edges {
            degreeMap[e.sourceId, default: 0] += 1
            degreeMap[e.targetId, default: 0] += 1
        }

        let (clusteredDrafts, clusters, positions) = computeHierarchicalGalaxyLayout(drafts: drafts, edges: edges, degreeMap: degreeMap)

        let rows = clusteredDrafts.map { draft in
            let position = positions[draft.id] ?? (0, 0)
            let node = GalaxyNode(id: draft.id, kind: draft.kind, title: draft.title, summary: draft.summary,
                                  roomId: draft.roomId, filePath: draft.filePath, clusterId: draft.clusterId,
                                  clusterLabel: draft.clusterLabel, posX: position.0, posY: position.1,
                                  importance: draft.importance, updatedAt: draft.updatedAt, degree: degreeMap[draft.id] ?? 0)
            return PreparedRow(draft: draft, node: node)
        }
        return PreparedGraph(rows: rows, edges: edges, clusters: clusters)
    }

    private func isInvalidated(_ relativePath: String, by paths: Set<String>) -> Bool {
        var candidate = relativePath
        while !paths.isEmpty, !candidate.isEmpty {
            if paths.contains(candidate) { return true }
            candidate = (candidate as NSString).deletingLastPathComponent
        }
        return false
    }

    private func updateSemanticNeighbors(_ drafts: [RawDraftNode]) -> [[(Int, Double)]] {
        let ids = drafts.map(\.id)
        let count = ids.count

        var cache: SemanticCache
        var sources: Set<Int> = []
        if let previous = semanticCache, previous.ids == ids {
            cache = previous
            semanticCache = nil
            let changed = drafts.indices.filter { index in
                drafts[index].tokens != cache.sourceTokens[index] || drafts[index].vector != cache.vectors[index]
            }
            for index in changed {
                let former = Set(cache.keywords[index])
                let updated = firstDistinctTerms(drafts[index].tokens, limit: 25)
                let newer = Set(updated)
                sources.insert(index)
                if count <= 300 {
                    sources.formUnion(drafts.indices)
                } else {
                    // A changed vector can also affect the fallback neighborhood of nearby nodes.
                    let lower = max(0, index - 14)
                    let upper = min(count, 1800, index + 16)
                    if lower < upper { sources.formUnion(lower..<upper) }
                }
                for word in former.union(newer) {
                    let before = cache.postings[word, default: []]
                    let removed = !newer.contains(word)
                    let added = !former.contains(word)
                    if removed { cache.postings[word]?.removeAll { $0 == index } }
                    if added {
                        cache.postings[word, default: []].append(index)
                        cache.postings[word]?.sort()
                    }
                    let after = cache.postings[word, default: []]
                    // A token crossing the frequency cap invalidates both its prior and current sources.
                    if before.count <= 80 || after.count <= 80 {
                        sources.formUnion(before)
                        sources.formUnion(after)
                    }
                }
                cache.sourceTokens[index] = drafts[index].tokens
                cache.keywords[index] = updated
                cache.vectors[index] = drafts[index].vector
            }
        } else {
            let tokens = drafts.map(\.tokens)
            let keysets = tokens.map { firstDistinctTerms($0, limit: 25) }
            var postings: [String: [Int]] = [:]
            for (index, words) in keysets.enumerated() {
                for word in words { postings[word, default: []].append(index) }
            }
            cache = SemanticCache(ids: ids, sourceTokens: tokens, vectors: drafts.map(\.vector),
                                  keywords: keysets, postings: postings, neighbors: Array(repeating: [], count: count))
            sources = Set(drafts.indices)
        }

        for i in sources {
            var candidates: Set<Int> = []
            if count <= 300 {
                candidates = Set(drafts.indices)
                candidates.remove(i)
            } else {
                for word in cache.keywords[i].prefix(18) {
                    if let postings = cache.postings[word], postings.count <= 80 {
                        candidates.formUnion(postings.lazy.filter { $0 != i })
                    }
                    if candidates.count >= 60 { break }
                }
                if candidates.isEmpty && i < 1800 {
                    candidates.formUnion(max(0, i - 15)..<min(count, i + 15))
                    candidates.remove(i)
                }
            }
            let vector = cache.vectors[i]
            cache.neighbors[i] = Array(candidates.compactMap { j -> (Int, Double)? in
                let similarity = dotProductSIMD(vector, cache.vectors[j])
                return similarity >= 0.30 ? (j, Double(similarity)) : nil
            }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.prefix(3))
        }
        semanticCache = cache
        return cache.neighbors
    }

    private func computeHierarchicalGalaxyLayout(
        drafts: [RawDraftNode],
        edges: [GalaxyEdge],
        degreeMap: [String: Int]
    ) -> ([RawDraftNode], [GalaxyCluster], [String: (Double, Double)]) {
        var outDrafts = drafts
        guard !outDrafts.isEmpty else { return ([], [], [:]) }

        // Assign each node to a meaningful cluster:
        // - Global memories -> "c-memory" ("核心记忆")
        // - Shared skills -> "c-skills" ("共享技能")
        // - Tasks & their docs -> clustered by room/topic (merges small singletons into top keyword communities when many rooms exist)
        let roomTitleByNodeID = Dictionary(outDrafts.lazy.filter { $0.kind == .task }.map { ($0.id, $0.title) },
                                           uniquingKeysWith: { first, _ in first })
        var clusterBuckets: [String: (label: String, indices: [Int])] = [:]

        for i in 0..<outDrafts.count {
            let d = outDrafts[i]
            let cid: String
            let clabel: String
            switch d.kind {
            case .memory:
                cid = "c-memory"
                clabel = "长期记忆"
            case .skill:
                cid = "c-skills"
                clabel = "共享 Skill"
            case .task, .doc:
                if let rid = d.roomId {
                    let roomTitle = roomTitleByNodeID["room-\(rid)"] ?? d.title
                    cid = "c-room-\(rid.prefix(8))"
                    clabel = String(roomTitle.prefix(12))
                } else {
                    cid = "c-workspace"
                    clabel = "工作区"
                }
            }
            outDrafts[i].clusterId = cid
            outDrafts[i].clusterLabel = clabel
            if clusterBuckets[cid] == nil {
                clusterBuckets[cid] = (clabel, [i])
            } else {
                clusterBuckets[cid]?.indices.append(i)
            }
        }

        // If clusters exceed 16 (e.g. hundreds of historical rooms), merge smallest tail clusters by dominant token
        // so L0 Macro Galaxy view ALWAYS stays clean (8–18 nebulae even at 50,000 stars!)
        var orderedClusters = clusterBuckets.map { (id: $0.key, label: $0.value.label, indices: $0.value.indices) }
            .sorted { $0.indices.count != $1.indices.count ? $0.indices.count > $1.indices.count : $0.id < $1.id }

        if orderedClusters.count > 16 {
            let head = Array(orderedClusters.prefix(15))
            let tailIndices = orderedClusters.dropFirst(15).flatMap(\.indices)
            for idx in tailIndices {
                outDrafts[idx].clusterId = "c-archive"
                outDrafts[idx].clusterLabel = "归档星云"
            }
            orderedClusters = head + [(id: "c-archive", label: "归档星云", indices: tailIndices)]
        }

        // Place clusters on a graceful golden-angle galaxy spiral in world coordinates [-1000...1000]
        let goldenAngle = 2.399963229728653
        var clusters: [GalaxyCluster] = []
        var positions: [String: (Double, Double)] = [:]

        for (cIdx, bucket) in orderedClusters.enumerated() {
            let count = bucket.indices.count
            let clusterRadius = max(72.0, min(260.0, 52.0 + sqrt(Double(count)) * 34.0))
            let spiralDist = cIdx == 0 ? 0.0 : (175.0 + sqrt(Double(cIdx)) * 165.0)
            let angle = Double(cIdx) * goldenAngle + 0.45
            let cx = cos(angle) * spiralDist
            let cy = sin(angle) * spiralDist * 0.78

            clusters.append(GalaxyCluster(
                id: bucket.id,
                label: bucket.label,
                colorIndex: cIdx % 6,
                centerX: cx,
                centerY: cy,
                radius: clusterRadius,
                nodeCount: count
            ))

            // Sort nodes inside cluster by importance + degree so main stars sit near the nebula core
            let sortedIndices = bucket.indices.sorted { a, b in
                let scoreA = outDrafts[a].importance + Double(degreeMap[outDrafts[a].id] ?? 0) * 0.15
                let scoreB = outDrafts[b].importance + Double(degreeMap[outDrafts[b].id] ?? 0) * 0.15
                return scoreA != scoreB ? scoreA > scoreB : outDrafts[a].id < outDrafts[b].id
            }

            for (localIdx, nodeIdx) in sortedIndices.enumerated() {
                let r: Double
                let theta: Double
                if localIdx == 0 {
                    r = 0.0
                    theta = 0.0
                } else {
                    let frac = sqrt(Double(localIdx) / Double(max(1, sortedIndices.count)))
                    r = (26.0 + frac * (clusterRadius - 22.0))
                    theta = Double(localIdx) * goldenAngle + Double(cIdx) * 0.7
                }
                let nx = cx + cos(theta) * r
                let ny = cy + sin(theta) * r
                positions[outDrafts[nodeIdx].id] = (nx, ny)
                outDrafts[nodeIdx].importance += Double(degreeMap[outDrafts[nodeIdx].id] ?? 0) * 0.12
            }
        }

        return (outDrafts, clusters, positions)
    }

    private func publish(_ graph: PreparedGraph) throws {
        guard let connection else { throw LocalSQLite.Failure(message: "银河索引数据库无法打开") }
        let oldRows = publishedRows
        let newRows = Dictionary(graph.rows.map { ($0.node.id, $0) }, uniquingKeysWith: { first, _ in first })
        let removed = oldRows?.keys.filter { newRows[$0] == nil } ?? []
        let changed = graph.rows.filter { oldRows?[$0.node.id] != $0 }
        let searchable = changed.filter { row in
            guard let previous = oldRows?[row.node.id]?.draft else { return true }
            return previous.title != row.draft.title || previous.summary != row.draft.summary || previous.tokens != row.draft.tokens
        }
        let oldEdges = oldRows == nil ? Set<GalaxyEdge>() : Set(cachedSnapshot.edges)
        let newEdges = Set(graph.edges)
        let oldClusters = oldRows == nil ? Set<GalaxyCluster>() : Set(cachedSnapshot.clusters)
        let newClusters = Set(graph.clusters)
        let removedEdges = oldEdges.subtracting(newEdges)
        let addedEdges = newEdges.subtracting(oldEdges)
        let removedClusters = oldClusters.subtracting(newClusters)
        let addedClusters = newClusters.subtracting(oldClusters)
        let replacedSearchIDs = searchable.filter { oldRows?[$0.node.id] != nil }.map(\.node.id)

        try connection.transaction {
            if oldRows == nil {
                for table in ["nodes", "nodes_fts", "edges", "clusters"] {
                    try connection.run("DELETE FROM " + table)
                }
            } else {
                try connection.changes("DELETE FROM nodes_fts WHERE id = ?", (removed + replacedSearchIDs).map { [.text($0)] })
                try connection.changes("DELETE FROM nodes WHERE id = ?", removed.map { [.text($0)] })
                try connection.changes("DELETE FROM edges WHERE source_id = ? AND target_id = ?",
                                       removedEdges.map { [.text($0.sourceId), .text($0.targetId)] })
                try connection.changes("DELETE FROM clusters WHERE id = ?", removedClusters.map { [.text($0.id)] })
            }
            try connection.changes("""
                INSERT OR REPLACE INTO nodes
                (id, kind, title, summary, body, room_id, file_path, cluster_id, cluster_label, pos_x, pos_y, importance, updated_at, embedding)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, changed.map { row in
                    let d = row.draft
                    let embedding = d.vector.withUnsafeBytes { Data($0) }
                    return [.text(d.id), .text(d.kind.rawValue), .text(d.title), .text(d.summary), .text(d.body),
                            .textOrNull(d.roomId), .textOrNull(d.filePath), .text(d.clusterId), .text(d.clusterLabel),
                            .real(row.node.posX), .real(row.node.posY), .real(d.importance),
                            .real(d.updatedAt.timeIntervalSince1970), .blob(embedding)]
                })
            try connection.changes("INSERT INTO nodes_fts (id, title, summary, tokens) VALUES (?, ?, ?, ?)",
                                   searchable.map { [.text($0.draft.id), .text($0.draft.title), .text($0.draft.summary), .text($0.draft.tokens.joined(separator: " "))] })
            try connection.changes("INSERT OR REPLACE INTO edges (source_id, target_id, weight, relation) VALUES (?, ?, ?, ?)",
                                   addedEdges.map { [.text($0.sourceId), .text($0.targetId), .real($0.weight), .text($0.relation)] })
            try connection.changes("""
                INSERT OR REPLACE INTO clusters (id, label, color_index, center_x, center_y, radius, node_count)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, addedClusters.map { [.text($0.id), .text($0.label), .integer(Int64($0.colorIndex)),
                                          .real($0.centerX), .real($0.centerY), .real($0.radius), .integer(Int64($0.nodeCount))] })
        }

        var adjacency: [String: [(String, Double)]] = [:]
        for edge in graph.edges {
            adjacency[edge.sourceId, default: []].append((edge.targetId, edge.weight))
            adjacency[edge.targetId, default: []].append((edge.sourceId, edge.weight))
        }
        publishedRows = newRows
        cachedNodeById = newRows.mapValues(\.node)
        cachedVectors = newRows.mapValues { $0.draft.vector }
        cachedAdjacency = adjacency
        cachedSnapshot = GalaxySnapshot(nodes: graph.rows.map(\.node), edges: graph.edges, clusters: graph.clusters, indexedAt: Date())
    }

    private func loadCacheFromDB() {
        guard let db else { return }
        var loadedEdges: [GalaxyEdge] = []
        var adj: [String: [(String, Double)]] = [:]
        var degreeMap: [String: Int] = [:]

        var edgeStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT source_id, target_id, weight, relation FROM edges;", -1, &edgeStmt, nil) == SQLITE_OK {
            while sqlite3_step(edgeStmt) == SQLITE_ROW {
                let s = readText(edgeStmt, 0)
                let t = readText(edgeStmt, 1)
                let w = sqlite3_column_double(edgeStmt, 2)
                let r = readText(edgeStmt, 3)
                loadedEdges.append(GalaxyEdge(sourceId: s, targetId: t, weight: w, relation: r))
                adj[s, default: []].append((t, w))
                adj[t, default: []].append((s, w))
                degreeMap[s, default: 0] += 1
                degreeMap[t, default: 0] += 1
            }
            sqlite3_finalize(edgeStmt)
        }

        var loadedNodes: [GalaxyNode] = []
        var vectors: [String: [Float]] = [:]
        var nodeStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT id, kind, title, summary, room_id, file_path, cluster_id, cluster_label, pos_x, pos_y, importance, updated_at, embedding FROM nodes;",
            -1,
            &nodeStmt,
            nil
        ) == SQLITE_OK {
            while sqlite3_step(nodeStmt) == SQLITE_ROW {
                let id = readText(nodeStmt, 0)
                let kind = GalaxyNodeKind(rawValue: readText(nodeStmt, 1)) ?? .doc
                let title = readText(nodeStmt, 2)
                let summary = readText(nodeStmt, 3)
                let roomId = readOptionalText(nodeStmt, 4)
                let filePath = readOptionalText(nodeStmt, 5)
                let clusterId = readText(nodeStmt, 6)
                let clusterLabel = readText(nodeStmt, 7)
                let px = sqlite3_column_double(nodeStmt, 8)
                let py = sqlite3_column_double(nodeStmt, 9)
                let imp = sqlite3_column_double(nodeStmt, 10)
                let ts = sqlite3_column_double(nodeStmt, 11)

                if let blobPtr = sqlite3_column_blob(nodeStmt, 12) {
                    let byteCount = Int(sqlite3_column_bytes(nodeStmt, 12))
                    let floatCount = byteCount / MemoryLayout<Float>.size
                    if floatCount == vectorDim {
                        let ptr = blobPtr.assumingMemoryBound(to: Float.self)
                        vectors[id] = Array(UnsafeBufferPointer(start: ptr, count: floatCount))
                    }
                }

                loadedNodes.append(GalaxyNode(
                    id: id,
                    kind: kind,
                    title: title,
                    summary: summary,
                    roomId: roomId,
                    filePath: filePath,
                    clusterId: clusterId,
                    clusterLabel: clusterLabel,
                    posX: px,
                    posY: py,
                    importance: imp,
                    updatedAt: Date(timeIntervalSince1970: ts),
                    degree: degreeMap[id] ?? 0
                ))
            }
            sqlite3_finalize(nodeStmt)
        }

        var loadedClusters: [GalaxyCluster] = []
        var clusterStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT id, label, color_index, center_x, center_y, radius, node_count FROM clusters;", -1, &clusterStmt, nil) == SQLITE_OK {
            while sqlite3_step(clusterStmt) == SQLITE_ROW {
                loadedClusters.append(GalaxyCluster(
                    id: readText(clusterStmt, 0),
                    label: readText(clusterStmt, 1),
                    colorIndex: Int(sqlite3_column_int(clusterStmt, 2)),
                    centerX: sqlite3_column_double(clusterStmt, 3),
                    centerY: sqlite3_column_double(clusterStmt, 4),
                    radius: sqlite3_column_double(clusterStmt, 5),
                    nodeCount: Int(sqlite3_column_int(clusterStmt, 6))
                ))
            }
            sqlite3_finalize(clusterStmt)
        }

        self.cachedNodeById = Dictionary(loadedNodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.cachedVectors = vectors
        self.cachedAdjacency = adj
        self.cachedSnapshot = GalaxySnapshot(nodes: loadedNodes, edges: loadedEdges, clusters: loadedClusters, indexedAt: Date())
    }

    // MARK: - Hybrid RRF + HippoRAG 2 Personalized PageRank Search

    private func performHybridPPRSearch(query: String, limit: Int, excludingRoomId: String?) -> [GalaxySearchHit] {
        guard !cachedSnapshot.nodes.isEmpty else { return [] }
        let nodeById = cachedNodeById

        let queryTokens = extractTokens(query)
        let queryVec = computeSemanticVector(text: query, tokens: queryTokens)

        // 1. Lexical FTS5 BM25 Top-30
        var bm25Ranks: [String: Int] = [:]
        if let db, !queryTokens.isEmpty {
            let ftsTerms = firstDistinctTerms(queryTokens, limit: 8)
                .map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"" }
                .joined(separator: " OR ")
            let sql = "SELECT id FROM nodes_fts WHERE nodes_fts MATCH ? ORDER BY bm25(nodes_fts) LIMIT 30;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, 1, ftsTerms)
                var rank = 1
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = readText(stmt, 0)
                    bm25Ranks[id] = rank
                    rank += 1
                }
                sqlite3_finalize(stmt)
            }
        }

        // 2. Dense Vector SIMD Cosine Top-30
        var vecScores: [(String, Float)] = []
        vecScores.reserveCapacity(cachedVectors.count)
        for (id, vec) in cachedVectors {
            let sim = dotProductSIMD(queryVec, vec)
            if sim > 0.14 {
                vecScores.append((id, sim))
            }
        }
        vecScores.sort { $0.1 > $1.1 }
        var vecRanks: [String: Int] = [:]
        for (idx, item) in vecScores.prefix(30).enumerated() {
            vecRanks[item.0] = idx + 1
        }

        // 3. Reciprocal Rank Fusion (RRF, k = 60)
        let k = 60.0
        var rrfScores: [String: Double] = [:]
        let allCandidates = Set(bm25Ranks.keys).union(vecRanks.keys)
        for id in allCandidates {
            var s = 0.0
            if let r = bm25Ranks[id] { s += 1.0 / (k + Double(r)) }
            if let r = vecRanks[id] { s += 1.0 / (k + Double(r)) }
            rrfScores[id] = s
        }

        // 4. HippoRAG 2 Personalized PageRank (2-hop associative diffusion over edges)
        var pprScores = rrfScores
        let damping = 0.35
        for _ in 0..<2 {
            var nextScores = rrfScores
            for (src, score) in pprScores where score > 0.002 {
                guard let neighbors = cachedAdjacency[src], !neighbors.isEmpty else { continue }
                let totalWeight = neighbors.reduce(0.0) { $0 + $1.1 }
                guard totalWeight > 0 else { continue }
                for (dst, w) in neighbors {
                    nextScores[dst, default: 0.0] += damping * score * (w / totalWeight)
                }
            }
            pprScores = nextScores
        }

        // 5. Rank & filter
        var hits: [GalaxySearchHit] = []
        for (id, score) in pprScores {
            guard let node = nodeById[id] else { continue }
            if let ex = excludingRoomId, node.roomId == ex { continue }
            let sourceTag: String
            if bm25Ranks[id] != nil && vecRanks[id] != nil {
                sourceTag = "精准+语义"
            } else if bm25Ranks[id] != nil {
                sourceTag = "关键词命中"
            } else if vecRanks[id] != nil {
                sourceTag = "语义召回"
            } else {
                sourceTag = "星轨关联"
            }
            hits.append(GalaxySearchHit(node: node, score: score, matchSource: sourceTag))
        }

        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.id < $1.id }
        return Array(hits.prefix(limit))
    }

    // MARK: - NLP Tokenization & Accelerate vDSP Vector Math

    private func firstDistinctTerms(_ tokens: [String], limit: Int) -> [String] {
        let capacity = min(tokens.count, limit)
        guard capacity > 0 else { return [] }
        var seen = Set<String>(minimumCapacity: capacity)
        var terms: [String] = []
        terms.reserveCapacity(capacity)
        // A lazy collection can reevaluate its predicate while deriving slice bounds.
        for token in tokens where seen.insert(token).inserted {
            terms.append(token)
            if terms.count == limit { break }
        }
        return terms
    }

    private func extractTokens(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = trimmed
        var tokens: [String] = []
        tokenizer.enumerateTokens(in: trimmed.startIndex..<trimmed.endIndex) { range, _ in
            let tok = trimmed[range].lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
            if tok.count >= 2 || (tok.count == 1 && tok.unicodeScalars.first.map({ $0.value >= 0x4E00 && $0.value <= 0x9FFF }) == true) {
                tokens.append(tok)
            }
            return tokens.count < 160
        }
        return tokens
    }

    private func computeSemanticVector(text: String, tokens: [String]) -> [Float] {
        var vec = [Float](repeating: 0, count: vectorDim)
        guard !tokens.isEmpty else { return vec }

        // 1. Multi-scale word + character bigram feature hashing (works 100% offline for CJK & English)
        for tok in tokens {
            addHashedFeature(tok, weight: 1.0, into: &vec)
            let chars = Array(tok)
            if chars.count >= 3 {
                for i in 0..<(chars.count - 1) {
                    let bigram = String(chars[i...i + 1])
                    addHashedFeature(bigram, weight: 0.45, into: &vec)
                }
            }
        }

        // 2. L2 normalize using Accelerate vDSP
        var sumSq: Float = 0
        vDSP_svesq(vec, 1, &sumSq, vDSP_Length(vectorDim))
        let norm = sqrt(sumSq)
        if norm > 1e-6 {
            var invNorm = 1.0 / norm
            vDSP_vsmul(vec, 1, &invNorm, &vec, 1, vDSP_Length(vectorDim))
        }
        return vec
    }

    private func addHashedFeature(_ feature: String, weight: Float, into vec: inout [Float]) {
        // FNV-1a 64-bit deterministic hash (stable across launches)
        var hash: UInt64 = 14695981039346656037
        for b in feature.utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        let idx1 = Int(hash % UInt64(vectorDim))
        let sign1: Float = ((hash >> 32) & 1) == 0 ? 1.0 : -1.0
        vec[idx1] += weight * sign1

        let idx2 = Int((hash >> 16) % UInt64(vectorDim))
        let sign2: Float = ((hash >> 48) & 1) == 0 ? 1.0 : -1.0
        vec[idx2] += (weight * 0.5) * sign2
    }

    private func dotProductSIMD(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == vectorDim, b.count == vectorDim else { return 0 }
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(vectorDim))
        return result
    }

    // MARK: - Text & SQLite Helpers

    private func splitMemoryIntoUnits(_ text: String) -> [(title: String, body: String)] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var units: [(String, String)] = []
        var currentTitle = "全局核心偏好"
        var currentBody: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                if !currentBody.isEmpty {
                    units.append((currentTitle, currentBody.joined(separator: "\n")))
                    currentBody.removeAll()
                }
                currentTitle = trimmed.drop(while: { $0 == "#" || $0 == " " }).description
            } else if trimmed.hasPrefix("- ") && trimmed.count > 10 {
                // Split rich bullet preferences into individual memory stars
                let cleanBullet = String(trimmed.dropFirst(2))
                let parts = cleanBullet.split(separator: "：", maxSplits: 1)
                if parts.count == 2 {
                    units.append((String(parts[0]), String(parts[1])))
                } else {
                    currentBody.append(cleanBullet)
                }
            } else if !trimmed.isEmpty {
                currentBody.append(trimmed)
            }
        }
        if !currentBody.isEmpty {
            units.append((currentTitle, currentBody.joined(separator: "\n")))
        }
        return units.isEmpty ? [("全局长期记忆", text)] : units
    }

    private func extractSkillDescription(from markdown: String) -> String? {
        for line in markdown.split(separator: "\n").prefix(15) {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.lowercased().hasPrefix("description:") {
                return String(s.dropFirst(12)).trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"'")))
            }
        }
        return nil
    }

    private func cleanOneLine(_ text: String, limit: Int) -> String {
        let compact = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(compact.prefix(limit))
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            bindText(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func readText(_ stmt: OpaquePointer?, _ col: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, col) else { return "" }
        return String(cString: cStr)
    }

    private func readOptionalText(_ stmt: OpaquePointer?, _ col: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, col) else { return nil }
        return String(cString: cStr)
    }
}
