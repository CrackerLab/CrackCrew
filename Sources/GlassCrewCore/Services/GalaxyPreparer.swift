import Foundation

struct PreparedGraph: Sendable {
    struct Draft: Equatable, Sendable {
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

    struct Row: Equatable, Sendable {
        let draft: Draft
        let node: GalaxyNode
    }

    let sequence: UInt64
    let rows: [Row]
    let edges: [GalaxyEdge]
    let clusters: [GalaxyCluster]
}

actor GalaxyPreparer {
    private let workspace: WorkspaceManager
    private var indexedRooms: [UUID: [PreparedGraph.Draft]] = [:]
    private var indexedMemory: (String, [PreparedGraph.Draft])?
    private var indexedSkills: [String: (Date, PreparedGraph.Draft)] = [:]
    private var semanticCache: SemanticCache?
    private var preparationSequence: UInt64 = 0

    init(workspace: WorkspaceManager) {
        self.workspace = workspace
    }

    // MARK: - Ingestion, Incremental Graph, and Community Clustering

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

    func prepareGraph(rooms: [TaskRoom], changedRoomIDs: Set<UUID>?,
                              invalidatedPaths: Set<String>, forceFileRefresh: Bool) -> PreparedGraph {
        preparationSequence += 1
        let ws = workspace
        let fm = FileManager.default
        let changedPaths = Set(invalidatedPaths.compactMap {
            WorkspaceManager.relativePath(of: URL(fileURLWithPath: $0), inside: ws.rootURL)
        })
        var drafts: [PreparedGraph.Draft] = []

        // 1. Index Global Long-Term Memory (split by markdown headings / bullets into semantic memory stars)
        let memoryText = ws.readGlobalMemory()
        if let indexedMemory, indexedMemory.0 == memoryText {
            drafts.append(contentsOf: indexedMemory.1)
        } else {
            var memoryNodes: [PreparedGraph.Draft] = []
            let memorySections = splitMemoryIntoUnits(memoryText)
            for (idx, sec) in memorySections.enumerated() {
                let full = "\(sec.title)\n\(sec.body)"
                let toks = GalaxySearchText.extractTokens(full)
                memoryNodes.append(PreparedGraph.Draft(
                    id: "mem-\(idx)",
                    kind: .memory,
                    title: sec.title,
                    summary: String(sec.body.prefix(180)),
                    body: sec.body,
                    roomId: nil,
                    filePath: ws.globalMemoryURL.path,
                    updatedAt: Date(),
                    tokens: toks,
                    vector: GalaxySearchText.computeSemanticVector(text: full, tokens: toks),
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
            let toks = GalaxySearchText.extractTokens(full)
            let node = PreparedGraph.Draft(
                id: "skill-\(skillName)",
                kind: .skill,
                title: skillName,
                summary: desc,
                body: String(raw.prefix(2500)),
                roomId: nil,
                filePath: skillURL.path,
                updatedAt: modified,
                tokens: toks,
                vector: GalaxySearchText.computeSemanticVector(text: full, tokens: toks),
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
            let previousDocs = Dictionary(former.dropFirst().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var roomDrafts: [PreparedGraph.Draft] = []
            let dir = ws.roomDirectory(for: room)
            let briefURL = dir.appendingPathComponent("notes/BRIEF.md")
            let briefText = (try? String(contentsOf: briefURL, encoding: .utf8)) ?? ""
            // Counts above 17 already reach the maximum conversation importance.
            let recentMessages = Array(room.messages.reversed().lazy
                .filter { $0.senderType.isConversationContent && !$0.isStreaming }
                .prefix(17))
            let msgDigest = recentMessages.prefix(8).reversed()
                .map { "\($0.senderName): \(String($0.content.prefix(280)))" }
                .joined(separator: "\n")

            let roomBody = [briefText, msgDigest].filter { !$0.isEmpty }.joined(separator: "\n\n")
            let roomSummary: String = {
                if !briefText.isEmpty { return cleanOneLine(briefText, limit: 180) }
                if let last = recentMessages.first {
                    return cleanOneLine(last.content, limit: 180)
                }
                return "任务工作区"
            }()

            let full = "\(room.title)\n\(roomBody)"
            let toks = GalaxySearchText.extractTokens(full)
            let roomNodeId = GalaxyRAGEngine.roomNodeID(room.id)
            roomDrafts.append(PreparedGraph.Draft(
                id: roomNodeId,
                kind: .task,
                title: room.title,
                summary: roomSummary,
                body: String(roomBody.prefix(4000)),
                roomId: room.id.uuidString,
                filePath: dir.path,
                updatedAt: room.updatedAt,
                tokens: toks,
                vector: GalaxySearchText.computeSemanticVector(text: full, tokens: toks),
                importance: 1.30 + min(0.5, Double(recentMessages.count) * 0.03)
            ))

            // Index files inside room folder
            var docDrafts: [PreparedGraph.Draft] = []
            var seenDocIDs: Set<String> = []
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
                    guard seenDocIDs.insert(id).inserted else { continue }
                    let date = vals.contentModificationDate ?? room.updatedAt
                    if !forceFileRefresh, !isInvalidated("Tasks/\(room.folderName)/\(rel)", by: changedPaths),
                       let cached = previousDocs[id], date == cached.updatedAt, former.first?.title == room.title,
                       cached.filePath?.utf8.elementsEqual(fileURL.path.utf8) == true {
                        docDrafts.append(cached)
                        continue
                    }

                    let ext = fileURL.pathExtension.lowercased()
                    var contentText = ""
                    if readableExts.contains(ext), (vals.fileSize ?? 0) < 256_000 {
                        contentText = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
                    }
                    let summary = contentText.isEmpty ? "任务「\(room.title)」附件文件" : cleanOneLine(contentText, limit: 160)
                    let docFull = "\(name) \(room.title)\n\(String(contentText.prefix(2000)))"
                    let docToks = GalaxySearchText.extractTokens(docFull)
                    docDrafts.append(PreparedGraph.Draft(
                        id: id,
                        kind: .doc,
                        title: name,
                        summary: summary,
                        body: String(contentText.prefix(3500)),
                        roomId: room.id.uuidString,
                        filePath: fileURL.path,
                        updatedAt: date,
                        tokens: docToks,
                        vector: GalaxySearchText.computeSemanticVector(text: docFull, tokens: docToks),
                        importance: name == "BRIEF.md" ? 1.25 : 0.95
                    ))
                }
            }
            docDrafts.sort { $0.id < $1.id }
            roomDrafts.append(contentsOf: docDrafts)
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
            return PreparedGraph.Row(draft: draft, node: node)
        }
        return PreparedGraph(sequence: preparationSequence, rows: rows, edges: edges, clusters: clusters)
    }

    private func isInvalidated(_ relativePath: String, by paths: Set<String>) -> Bool {
        var candidate = relativePath
        while !paths.isEmpty, !candidate.isEmpty {
            if paths.contains(candidate) { return true }
            candidate = (candidate as NSString).deletingLastPathComponent
        }
        return false
    }

    private func updateSemanticNeighbors(_ drafts: [PreparedGraph.Draft]) -> [[(Int, Double)]] {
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
                let updated = GalaxySearchText.firstDistinctTerms(drafts[index].tokens, limit: 25)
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
            let keysets = tokens.map { GalaxySearchText.firstDistinctTerms($0, limit: 25) }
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
                let similarity = GalaxySearchText.dotProductSIMD(vector, cache.vectors[j])
                return similarity >= 0.30 ? (j, Double(similarity)) : nil
            }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.prefix(3))
        }
        semanticCache = cache
        return cache.neighbors
    }

    private func computeHierarchicalGalaxyLayout(
        drafts: [PreparedGraph.Draft],
        edges: [GalaxyEdge],
        degreeMap: [String: Int]
    ) -> ([PreparedGraph.Draft], [GalaxyCluster], [String: (Double, Double)]) {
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

    // MARK: - Markdown and Text Extraction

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
}
