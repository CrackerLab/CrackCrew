import Foundation
import SQLite3

actor GalaxyIndexStore {
    private let dbURL: URL
    private var connection: LocalSQLite?
    private var db: OpaquePointer? { connection?.handle }
    private var latestPublicationAttempt: UInt64 = 0
    private var publishedRows: [String: PreparedGraph.Row]?
    private var titleIDs: [String: [String]] = [:]
    private var cachedNodeById: [String: GalaxyNode] = [:] {
        didSet {
            var ids = [String: [String]]()
            for (id, node) in cachedNodeById { ids[node.title.lowercased(), default: []].append(id) }
            titleIDs = ids
        }
    }
    private var cachedSnapshot = GalaxySnapshot(nodes: [], edges: [], clusters: [], indexedAt: .distantPast)
    private var cachedVectors: [String: [Float]] = [:]
    private var cachedAdjacency: [String: [(String, Double)]] = [:]
    private var cachedFTSRowIDs: [String: [Int64]] = [:]
    private var cachedFTSDataVersion: Int64?

    init(dbURL: URL) {
        self.dbURL = dbURL
    }

    func currentSnapshot() -> GalaxySnapshot {
        ensureDatabaseOpen()
        return cachedSnapshot
    }

    func relatedRooms(to roomID: UUID, limit: Int) -> [(UUID, GalaxyNodeKind)] {
        guard limit > 0 else { return [] }
        ensureDatabaseOpen()
        var seen: Set<UUID> = [roomID]
        var related: [(UUID, GalaxyNodeKind)] = []
        for (id, _) in cachedAdjacency[GalaxyRAGEngine.roomNodeID(roomID)] ?? [] {
            guard related.count < limit else { break }
            guard let node = cachedNodeById[id], let value = node.roomId,
                  let otherRoom = UUID(uuidString: value), seen.insert(otherRoom).inserted else { continue }
            related.append((otherRoom, node.kind))
        }
        return related
    }

    func search(query: String, limit: Int, excludingRoomId: String?, allowedRoomIDs: Set<String>? = nil) -> [GalaxySearchHit] {
        guard limit > 0 else { return [] }
        ensureDatabaseOpen()
        return performHybridPPRSearch(query: query, limit: limit, excludingRoomId: excludingRoomId, allowedRoomIDs: allowedRoomIDs)
    }

    func publish(_ graph: PreparedGraph) -> GalaxySnapshot {
        // A later preparation can reach this actor first. Older graphs must never replace it,
        // including when the later transaction fails and the last committed snapshot is retained.
        guard graph.sequence > latestPublicationAttempt else { return cachedSnapshot }
        latestPublicationAttempt = graph.sequence
        ensureDatabaseOpen()
        do {
            try commit(graph)
        } catch {
            NSLog("CrackCrew galaxy index transaction failed: %@", error.localizedDescription)
        }
        return cachedSnapshot
    }

    private func ensureDatabaseOpen() {
        guard connection == nil else { return }
        openAndBootstrapDatabase()
        loadCacheFromDB()
    }

    // MARK: - SQLite Bootstrap and Publication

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

    private func commit(_ graph: PreparedGraph) throws {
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
        let deletedSearchIDs = removed + replacedSearchIDs

        let fts = try connection.transaction {
            var dataVersion: Int64 = 0
            try connection.rows("PRAGMA data_version") { dataVersion = sqlite3_column_int64($0, 0) }
            // The first publication rebuilds the tables. Later publications only rescan
            // row IDs if another connection changed the database.
            let refreshed = oldRows != nil && cachedFTSDataVersion != dataVersion
                ? try loadFTSRowIDs(connection) : nil
            if oldRows == nil {
                for table in ["nodes", "nodes_fts", "edges", "clusters"] {
                    try connection.run("DELETE FROM " + table)
                }
            } else {
                try deleteFTSRows(deletedSearchIDs, using: refreshed ?? cachedFTSRowIDs, connection: connection)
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
            let inserted = try insertFTSRows(searchable, connection: connection)
            try connection.changes("INSERT OR REPLACE INTO edges (source_id, target_id, weight, relation) VALUES (?, ?, ?, ?)",
                                   addedEdges.map { [.text($0.sourceId), .text($0.targetId), .real($0.weight), .text($0.relation)] })
            try connection.changes("""
                INSERT OR REPLACE INTO clusters (id, label, color_index, center_x, center_y, radius, node_count)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, addedClusters.map { [.text($0.id), .text($0.label), .integer(Int64($0.colorIndex)),
                                          .real($0.centerX), .real($0.centerY), .real($0.radius), .integer(Int64($0.nodeCount))] })
            return (dataVersion: dataVersion, refreshed: refreshed, inserted: inserted)
        }

        if let refreshed = fts.refreshed {
            cachedFTSRowIDs = refreshed
        } else if oldRows == nil {
            cachedFTSRowIDs.removeAll(keepingCapacity: true)
        }
        // Apply only the committed delta on the normal incremental path.
        for id in deletedSearchIDs { cachedFTSRowIDs.removeValue(forKey: id) }
        for (id, rowIDs) in fts.inserted { cachedFTSRowIDs[id, default: []].append(contentsOf: rowIDs) }
        cachedFTSDataVersion = fts.dataVersion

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

    private func loadFTSRowIDs(_ connection: LocalSQLite) throws -> [String: [Int64]] {
        var rowIDs: [String: [Int64]] = [:]
        try connection.rows("SELECT rowid, id FROM nodes_fts") {
            rowIDs[readText($0, 1), default: []].append(sqlite3_column_int64($0, 0))
        }
        return rowIDs
    }

    private func deleteFTSRows(
        _ ids: [String], using index: [String: [Int64]], connection: LocalSQLite
    ) throws {
        var direct: [[LocalSQLite.Value]] = []
        var fallback: [[LocalSQLite.Value]] = []
        for id in ids {
            if let rowIDs = index[id] {
                direct.append(contentsOf: rowIDs.map { [.integer($0), .text(id)] })
            } else {
                fallback.append([.text(id)])
            }
        }
        // Keep the ID predicate as a check on the logical key of the row.
        try connection.changes("DELETE FROM nodes_fts WHERE rowid = ? AND id = ?", direct)
        try connection.changes("DELETE FROM nodes_fts WHERE id = ?", fallback)
    }

    private func insertFTSRows(_ rows: [PreparedGraph.Row], connection: LocalSQLite) throws -> [String: [Int64]] {
        guard !rows.isEmpty else { return [:] }
        var highestID: Int64 = 0
        // BEGIN IMMEDIATE covers allocation and insertion. The ordered FTS cursor
        // supplies the largest current ID without scanning the virtual table.
        try connection.rows("SELECT rowid FROM nodes_fts ORDER BY rowid DESC LIMIT 1") {
            highestID = max(0, sqlite3_column_int64($0, 0))
        }

        var inserted: [String: [Int64]] = [:]
        if highestID > Int64.max - Int64(rows.count) {
            // Match SQLite's automatic ID allocation when the positive range is exhausted.
            for row in rows {
                try connection.run("INSERT INTO nodes_fts (id, title, summary, tokens) VALUES (?, ?, ?, ?)",
                                   ftsValues(row))
                inserted[row.draft.id, default: []].append(sqlite3_last_insert_rowid(connection.handle))
            }
            return inserted
        }

        let values = rows.enumerated().map { offset, row -> [LocalSQLite.Value] in
            let rowID = highestID + Int64(offset) + 1
            inserted[row.draft.id, default: []].append(rowID)
            return [.integer(rowID)] + ftsValues(row)
        }
        try connection.changes("INSERT INTO nodes_fts (rowid, id, title, summary, tokens) VALUES (?, ?, ?, ?, ?)", values)
        return inserted
    }

    private func ftsValues(_ row: PreparedGraph.Row) -> [LocalSQLite.Value] {
        let draft = row.draft
        return [.text(draft.id), .text(draft.title), .text(draft.summary), .text(draft.tokens.joined(separator: " "))]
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
                    if floatCount == GalaxySearchText.vectorDim {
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

    private func performHybridPPRSearch(query: String, limit: Int, excludingRoomId: String?, allowedRoomIDs: Set<String>?) -> [GalaxySearchHit] {
        guard !cachedSnapshot.nodes.isEmpty else { return [] }
        let nodeById = cachedNodeById
        let scope = allowedRoomIDs?.sorted()
        if scope?.isEmpty == true { return [] }
        func permitted(_ id: String) -> Bool {
            if allowedRoomIDs == nil && excludingRoomId == nil { return true }
            guard let node = nodeById[id] else { return false }
            if let excludingRoomId, node.roomId == excludingRoomId { return false }
            guard let allowedRoomIDs else { return true }
            guard let room = node.roomId else { return false }
            return allowedRoomIDs.contains(room)
        }

        let queryTokens = GalaxySearchText.extractTokens(query)
        let queryVec = GalaxySearchText.computeSemanticVector(text: query, tokens: queryTokens)

        // 1. Lexical FTS5 BM25 Top-30
        var bm25Ranks: [String: Int] = [:]
        if let db, !queryTokens.isEmpty {
            let ftsTerms = GalaxySearchText.firstDistinctTerms(queryTokens, limit: 8)
                .map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"" }
                .joined(separator: " OR ")
            // Apply the room filter before the top-30 cutoff, including for frequent terms.
            let sql: String
            if let scope {
                let slots = Array(repeating: "?", count: scope.count).joined(separator: ",")
                sql = "SELECT f.id FROM nodes_fts AS f JOIN nodes AS n ON n.id=f.id WHERE nodes_fts MATCH ? AND n.room_id IN (\(slots)) ORDER BY bm25(nodes_fts) LIMIT 30;"
            } else {
                sql = "SELECT id FROM nodes_fts WHERE nodes_fts MATCH ? ORDER BY bm25(nodes_fts) LIMIT 30;"
            }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, 1, ftsTerms)
                if let scope {
                    for (offset, room) in scope.enumerated() { bindText(stmt, Int32(offset + 2), room) }
                }
                var rank = 1
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = readText(stmt, 0)
                    guard permitted(id) else { continue }
                    bm25Ranks[id] = rank
                    rank += 1
                }
                sqlite3_finalize(stmt)
            }
        }

        // 2. Dense Vector SIMD Cosine Top-30
        var vecScores: [(String, Float)] = []
        vecScores.reserveCapacity(cachedVectors.count)
        for (id, vec) in cachedVectors where permitted(id) {
            let sim = GalaxySearchText.dotProductSIMD(queryVec, vec)
            if sim > 0.14 {
                vecScores.append((id, sim))
            }
        }
        vecScores.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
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
                let visible = allowedRoomIDs == nil && excludingRoomId == nil ? neighbors : neighbors.filter { permitted($0.0) }
                let totalWeight = visible.reduce(0.0) { $0 + $1.1 }
                guard totalWeight > 0 else { continue }
                for (dst, w) in visible {
                    nextScores[dst, default: 0.0] += damping * score * (w / totalWeight)
                }
            }
            pprScores = nextScores
        }

        // 5. A full title can be outside both candidate windows. Add it directly.
        // Only boost complete, independently delimited identifiers, never substrings.
        let titleHits = Set((titleIDs[query.lowercased()] ?? []).filter { permitted($0) })
        let identifier = query.count >= 4 && query.count <= 128 && query.contains(where: \.isNumber)
            && query.contains(where: \.isLetter)
            && query.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        var numberHits = Set<String>()
        if identifier, let match = try? NSRegularExpression(
            pattern: "(?<![A-Za-z0-9_-])" + NSRegularExpression.escapedPattern(for: query) + "(?![A-Za-z0-9_-])",
            options: .caseInsensitive
        ) {
            for id in bm25Ranks.keys {
                guard let node = nodeById[id] else { continue }
                let value = node.title + "\n" + node.summary
                if match.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil {
                    numberHits.insert(id)
                }
            }
        }
        for id in titleHits { pprScores[id, default: 0] += 2.0 }
        for id in numberHits { pprScores[id, default: 0] += 1.0 }

        var hits: [GalaxySearchHit] = []
        for (id, score) in pprScores {
            guard let node = nodeById[id] else { continue }
            if let ex = excludingRoomId, node.roomId == ex { continue }
            let sourceTag: String
            if titleHits.contains(id) {
                sourceTag = "精准标题"
            } else if numberHits.contains(id) {
                sourceTag = "精准编号"
            } else if bm25Ranks[id] != nil && vecRanks[id] != nil {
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

    // MARK: - SQLite Search Helpers

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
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
