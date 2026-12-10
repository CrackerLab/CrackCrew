namespace CrackCrew.Core;

public sealed class GalaxyIndexStore : AsyncActor
{
    private readonly string _dbURL;
    private LocalSQLite? _connection;
    private ulong _latestPublicationAttempt;
    private Dictionary<string, PreparedGraph.Row>? _publishedRows;
    private Dictionary<string, GalaxyNode> _cachedNodeById = [];
    private GalaxySnapshot _cachedSnapshot = new([], [], [], DateTimeOffset.MinValue);
    private Dictionary<string, float[]> _cachedVectors = [];
    private Dictionary<string, List<(string Id, double Weight)>> _cachedAdjacency = [];

    public GalaxyIndexStore(string dbURL)
    {
        _dbURL = dbURL;
    }

    public Task<GalaxySnapshot> CurrentSnapshot() => Exclusive(() =>
    {
        EnsureDatabaseOpen();
        return Task.FromResult(_cachedSnapshot);
    });

    public Task<List<(Guid RoomId, GalaxyNodeKind Kind)>> RelatedRooms(Guid roomID, int limit) => Exclusive(() =>
    {
        var related = new List<(Guid RoomId, GalaxyNodeKind Kind)>();
        if (limit <= 0) return Task.FromResult(related);
        EnsureDatabaseOpen();
        var seen = new HashSet<Guid> { roomID };
        if (_cachedAdjacency.TryGetValue(GalaxyRAGEngine.RoomNodeID(roomID), out var adjacency))
        {
            foreach (var (id, _) in adjacency)
            {
                if (related.Count >= limit) break;
                if (!_cachedNodeById.TryGetValue(id, out var node) || node.RoomId is not { } value
                    || !Guid.TryParse(value, out var otherRoom) || !seen.Add(otherRoom)) continue;
                related.Add((otherRoom, node.Kind));
            }
        }
        return Task.FromResult(related);
    });

    public Task<List<GalaxySearchHit>> Search(string query, int limit, string? excludingRoomId) => Exclusive(() =>
    {
        if (limit <= 0) return Task.FromResult(new List<GalaxySearchHit>());
        EnsureDatabaseOpen();
        return Task.FromResult(PerformHybridPPRSearch(query, limit, excludingRoomId));
    });

    public Task<GalaxySnapshot> Publish(PreparedGraph graph) => Exclusive(() =>
    {
        // A later preparation can reach this actor first. Older graphs must never replace it,
        // including when the later transaction fails and the last committed snapshot is retained.
        if (graph.Sequence <= _latestPublicationAttempt) return Task.FromResult(_cachedSnapshot);
        _latestPublicationAttempt = graph.Sequence;
        EnsureDatabaseOpen();
        try
        {
            Commit(graph);
        }
        catch (Exception error)
        {
            // NSLog("CrackCrew galaxy index transaction failed: %@", error.localizedDescription)
            Console.Error.WriteLine("CrackCrew galaxy index transaction failed: " + error.Message);
        }
        return Task.FromResult(_cachedSnapshot);
    });

    private void EnsureDatabaseOpen()
    {
        if (_connection is not null) return;
        OpenAndBootstrapDatabase();
        LoadCacheFromDB();
    }

    // MARK: - SQLite Bootstrap and Publication

    private void OpenAndBootstrapDatabase()
    {
        try
        {
            _connection = new LocalSQLite(_dbURL);
        }
        catch (LocalSQLiteException)
        {
            _connection = null;
        }
        if (_connection is null) return;

        Exec("PRAGMA journal_mode=WAL;");
        Exec("PRAGMA synchronous=NORMAL;");

        Exec("""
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
        """);

        Exec("""
        CREATE VIRTUAL TABLE IF NOT EXISTS nodes_fts USING fts5(
            id UNINDEXED,
            title,
            summary,
            tokens,
            tokenize='unicode61'
        );
        """);

        Exec("""
        CREATE TABLE IF NOT EXISTS edges (
            source_id TEXT NOT NULL,
            target_id TEXT NOT NULL,
            weight REAL NOT NULL,
            relation TEXT NOT NULL,
            PRIMARY KEY (source_id, target_id)
        );
        """);

        Exec("""
        CREATE TABLE IF NOT EXISTS clusters (
            id TEXT PRIMARY KEY,
            label TEXT NOT NULL,
            color_index INTEGER NOT NULL,
            center_x REAL NOT NULL,
            center_y REAL NOT NULL,
            radius REAL NOT NULL,
            node_count INTEGER NOT NULL
        );
        """);
    }

    /// Swift `execSQL` discards sqlite3_exec failures; keep the same fire-and-forget behaviour.
    private void Exec(string sql)
    {
        try
        {
            _connection!.Run(sql);
        }
        catch (LocalSQLiteException)
        {
        }
    }

    private void Commit(PreparedGraph graph)
    {
        var connection = _connection ?? throw new LocalSQLiteException("银河索引数据库无法打开");
        var oldRows = _publishedRows;
        var newRows = new Dictionary<string, PreparedGraph.Row>(StringComparer.Ordinal);
        foreach (var row in graph.Rows)
        {
            if (!newRows.ContainsKey(row.Node.Id)) newRows[row.Node.Id] = row;
        }
        var removed = oldRows is null
            ? []
            : oldRows.Keys.Where(id => !newRows.ContainsKey(id)).ToList();
        var changed = graph.Rows.Where(row =>
        {
            if (oldRows is null || !oldRows.TryGetValue(row.Node.Id, out var previous)) return true;
            return !previous.Equals(row);
        }).ToList();
        var searchable = changed.Where(row =>
        {
            if (oldRows is null || !oldRows.TryGetValue(row.Node.Id, out var cached)) return true;
            var previous = cached.Draft;
            return previous.Title != row.Draft.Title || previous.Summary != row.Draft.Summary
                || !previous.Tokens.SequenceEqual(row.Draft.Tokens, StringComparer.Ordinal);
        }).ToList();
        var oldEdges = oldRows is null ? new HashSet<GalaxyEdge>() : new HashSet<GalaxyEdge>(_cachedSnapshot.Edges);
        var newEdges = new HashSet<GalaxyEdge>(graph.Edges);
        var oldClusters = oldRows is null ? new HashSet<GalaxyCluster>() : new HashSet<GalaxyCluster>(_cachedSnapshot.Clusters);
        var newClusters = new HashSet<GalaxyCluster>(graph.Clusters);
        var removedEdges = new HashSet<GalaxyEdge>(oldEdges);
        removedEdges.ExceptWith(newEdges);
        var addedEdges = new HashSet<GalaxyEdge>(newEdges);
        addedEdges.ExceptWith(oldEdges);
        var removedClusters = new HashSet<GalaxyCluster>(oldClusters);
        removedClusters.ExceptWith(newClusters);
        var addedClusters = new HashSet<GalaxyCluster>(newClusters);
        addedClusters.ExceptWith(oldClusters);
        var replacedSearchIDs = searchable
            .Where(row => oldRows?.ContainsKey(row.Node.Id) == true)
            .Select(row => row.Node.Id)
            .ToList();

        connection.Transaction(() =>
        {
            if (oldRows is null)
            {
                foreach (var table in new[] { "nodes", "nodes_fts", "edges", "clusters" })
                {
                    connection.Run("DELETE FROM " + table);
                }
            }
            else
            {
                var removedSearchIds = new List<SqlValue[]>();
                foreach (var id in removed) removedSearchIds.Add([SqlValue.Text(id)]);
                foreach (var id in replacedSearchIDs) removedSearchIds.Add([SqlValue.Text(id)]);
                connection.Changes("DELETE FROM nodes_fts WHERE id = ?", removedSearchIds);
                connection.Changes("DELETE FROM nodes WHERE id = ?",
                    removed.Select(id => new[] { SqlValue.Text(id) }).ToList());
                connection.Changes("DELETE FROM edges WHERE source_id = ? AND target_id = ?",
                    removedEdges.Select(edge => new[]
                    {
                        SqlValue.Text(edge.SourceId), SqlValue.Text(edge.TargetId)
                    }).ToList());
                connection.Changes("DELETE FROM clusters WHERE id = ?",
                    removedClusters.Select(cluster => new[] { SqlValue.Text(cluster.Id) }).ToList());
            }
            connection.Changes("""
                INSERT OR REPLACE INTO nodes
                (id, kind, title, summary, body, room_id, file_path, cluster_id, cluster_label, pos_x, pos_y, importance, updated_at, embedding)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, changed.Select(row =>
            {
                var d = row.Draft;
                // 128 little-endian Float values (native byte order, like Swift's Data($0) bytes).
                var embedding = new byte[d.Vector.Length * sizeof(float)];
                Buffer.BlockCopy(d.Vector, 0, embedding, 0, embedding.Length);
                return new[]
                {
                    SqlValue.Text(d.Id), SqlValue.Text(d.Kind.RawValue()), SqlValue.Text(d.Title),
                    SqlValue.Text(d.Summary), SqlValue.Text(d.Body), SqlValue.TextOrNull(d.RoomId),
                    SqlValue.TextOrNull(d.FilePath), SqlValue.Text(d.ClusterId), SqlValue.Text(d.ClusterLabel),
                    SqlValue.Real(row.Node.PosX), SqlValue.Real(row.Node.PosY), SqlValue.Real(d.Importance),
                    SqlValue.Real(d.UpdatedAt.UnixSeconds()), SqlValue.Blob(embedding)
                };
            }).ToList());
            connection.Changes("INSERT INTO nodes_fts (id, title, summary, tokens) VALUES (?, ?, ?, ?)",
                searchable.Select(row => new[]
                {
                    SqlValue.Text(row.Draft.Id), SqlValue.Text(row.Draft.Title), SqlValue.Text(row.Draft.Summary),
                    SqlValue.Text(string.Join(" ", row.Draft.Tokens))
                }).ToList());
            connection.Changes("INSERT OR REPLACE INTO edges (source_id, target_id, weight, relation) VALUES (?, ?, ?, ?)",
                addedEdges.Select(edge => new[]
                {
                    SqlValue.Text(edge.SourceId), SqlValue.Text(edge.TargetId), SqlValue.Real(edge.Weight),
                    SqlValue.Text(edge.Relation)
                }).ToList());
            connection.Changes("""
                INSERT OR REPLACE INTO clusters (id, label, color_index, center_x, center_y, radius, node_count)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, addedClusters.Select(cluster => new[]
                {
                    SqlValue.Text(cluster.Id), SqlValue.Text(cluster.Label), SqlValue.Integer(cluster.ColorIndex),
                    SqlValue.Real(cluster.CenterX), SqlValue.Real(cluster.CenterY), SqlValue.Real(cluster.Radius),
                    SqlValue.Integer(cluster.NodeCount)
                }).ToList());
        });

        var adjacency = new Dictionary<string, List<(string Id, double Weight)>>(StringComparer.Ordinal);
        foreach (var edge in graph.Edges)
        {
            AdjacencyAdd(adjacency, edge.SourceId, (edge.TargetId, edge.Weight));
            AdjacencyAdd(adjacency, edge.TargetId, (edge.SourceId, edge.Weight));
        }
        _publishedRows = newRows;
        _cachedNodeById = new Dictionary<string, GalaxyNode>(StringComparer.Ordinal);
        foreach (var row in newRows) _cachedNodeById[row.Key] = row.Value.Node;
        _cachedVectors = newRows.ToDictionary(pair => pair.Key, pair => pair.Value.Draft.Vector, StringComparer.Ordinal);
        _cachedAdjacency = adjacency;
        _cachedSnapshot = new GalaxySnapshot(
            new ValueList<GalaxyNode>(graph.Rows.Select(row => row.Node)),
            new ValueList<GalaxyEdge>(graph.Edges),
            new ValueList<GalaxyCluster>(graph.Clusters),
            Dates.Now);
    }

    private static void AdjacencyAdd(Dictionary<string, List<(string Id, double Weight)>> adjacency, string id, (string Id, double Weight) entry)
    {
        if (!adjacency.TryGetValue(id, out var list))
        {
            list = [];
            adjacency[id] = list;
        }
        list.Add(entry);
    }

    private void LoadCacheFromDB()
    {
        var db = _connection;
        if (db is null) return;
        var loadedEdges = new List<GalaxyEdge>();
        var adj = new Dictionary<string, List<(string Id, double Weight)>>(StringComparer.Ordinal);
        var degreeMap = new Dictionary<string, int>(StringComparer.Ordinal);

        // The Swift loader checks each prepare result and silently skips a table on failure.
        try
        {
            db.Rows("SELECT source_id, target_id, weight, relation FROM edges;", row =>
            {
                var s = LocalSQLite.Text(row, 0);
                var t = LocalSQLite.Text(row, 1);
                var w = LocalSQLite.Double(row, 2);
                var r = LocalSQLite.Text(row, 3);
                loadedEdges.Add(new GalaxyEdge { SourceId = s, TargetId = t, Weight = w, Relation = r });
                AdjacencyAdd(adj, s, (t, w));
                AdjacencyAdd(adj, t, (s, w));
                degreeMap[s] = degreeMap.TryGetValue(s, out var sourceDegree) ? sourceDegree + 1 : 1;
                degreeMap[t] = degreeMap.TryGetValue(t, out var targetDegree) ? targetDegree + 1 : 1;
            });
        }
        catch (LocalSQLiteException)
        {
        }

        var loadedNodes = new List<GalaxyNode>();
        var vectors = new Dictionary<string, float[]>(StringComparer.Ordinal);
        try
        {
            db.Rows(
                "SELECT id, kind, title, summary, room_id, file_path, cluster_id, cluster_label, pos_x, pos_y, importance, updated_at, embedding FROM nodes;",
                row =>
                {
                    var id = LocalSQLite.Text(row, 0);
                    var kind = GalaxyNodeKindExtensions.Parse(LocalSQLite.Text(row, 1)) ?? GalaxyNodeKind.Doc;
                    var title = LocalSQLite.Text(row, 2);
                    var summary = LocalSQLite.Text(row, 3);
                    var roomId = LocalSQLite.OptionalText(row, 4);
                    var filePath = LocalSQLite.OptionalText(row, 5);
                    var clusterId = LocalSQLite.Text(row, 6);
                    var clusterLabel = LocalSQLite.Text(row, 7);
                    var px = LocalSQLite.Double(row, 8);
                    var py = LocalSQLite.Double(row, 9);
                    var imp = LocalSQLite.Double(row, 10);
                    var ts = LocalSQLite.Double(row, 11);

                    var blob = LocalSQLite.Blob(row, 12);
                    var floatCount = blob.Length / sizeof(float);
                    if (floatCount == GalaxySearchText.VectorDim)
                    {
                        var floats = new float[floatCount];
                        Buffer.BlockCopy(blob, 0, floats, 0, floatCount * sizeof(float));
                        vectors[id] = floats;
                    }

                    loadedNodes.Add(new GalaxyNode
                    {
                        Id = id,
                        Kind = kind,
                        Title = title,
                        Summary = summary,
                        RoomId = roomId,
                        FilePath = filePath,
                        ClusterId = clusterId,
                        ClusterLabel = clusterLabel,
                        PosX = px,
                        PosY = py,
                        Importance = imp,
                        UpdatedAt = Dates.FromUnixSeconds(ts),
                        Degree = degreeMap.TryGetValue(id, out var degree) ? degree : 0
                    });
                });
        }
        catch (LocalSQLiteException)
        {
        }

        var loadedClusters = new List<GalaxyCluster>();
        try
        {
            db.Rows("SELECT id, label, color_index, center_x, center_y, radius, node_count FROM clusters;", row =>
            {
                loadedClusters.Add(new GalaxyCluster
                {
                    Id = LocalSQLite.Text(row, 0),
                    Label = LocalSQLite.Text(row, 1),
                    ColorIndex = LocalSQLite.Int(row, 2),
                    CenterX = LocalSQLite.Double(row, 3),
                    CenterY = LocalSQLite.Double(row, 4),
                    Radius = LocalSQLite.Double(row, 5),
                    NodeCount = LocalSQLite.Int(row, 6)
                });
            });
        }
        catch (LocalSQLiteException)
        {
        }

        _cachedNodeById = new Dictionary<string, GalaxyNode>(StringComparer.Ordinal);
        foreach (var node in loadedNodes)
        {
            if (!_cachedNodeById.ContainsKey(node.Id)) _cachedNodeById[node.Id] = node;
        }
        _cachedVectors = vectors;
        _cachedAdjacency = adj;
        _cachedSnapshot = new GalaxySnapshot(
            new ValueList<GalaxyNode>(loadedNodes),
            new ValueList<GalaxyEdge>(loadedEdges),
            new ValueList<GalaxyCluster>(loadedClusters),
            Dates.Now);
    }

    // MARK: - Hybrid RRF + HippoRAG 2 Personalized PageRank Search

    private List<GalaxySearchHit> PerformHybridPPRSearch(string query, int limit, string? excludingRoomId)
    {
        if (_cachedSnapshot.Nodes.Count == 0) return [];
        var nodeById = _cachedNodeById;

        var queryTokens = GalaxySearchText.ExtractTokens(query);
        var queryVec = GalaxySearchText.ComputeSemanticVector(query, queryTokens);

        // 1. Lexical FTS5 BM25 Top-30
        var bm25Ranks = new Dictionary<string, int>(StringComparer.Ordinal);
        if (_connection is { } db && queryTokens.Count > 0)
        {
            var ftsTerms = string.Join(" OR ", GalaxySearchText.FirstDistinctTerms(queryTokens, 8)
                .Select(term => "\"" + term.Replace("\"", "") + "\""));
            var sql = "SELECT id FROM nodes_fts WHERE nodes_fts MATCH ? ORDER BY bm25(nodes_fts) LIMIT 30;";
            try
            {
                var rank = 1;
                db.Rows(sql, row => { bm25Ranks[LocalSQLite.Text(row, 0)] = rank++; }, SqlValue.Text(ftsTerms));
            }
            catch (LocalSQLiteException)
            {
                // Swift silently ignores a failed MATCH prepare.
            }
        }

        // 2. Dense Vector SIMD Cosine Top-30
        var vecScores = new List<(string Id, float Sim)>();
        vecScores.Capacity = _cachedVectors.Count;
        foreach (var (id, vec) in _cachedVectors)
        {
            var sim = GalaxySearchText.DotProduct(queryVec, vec);
            if (sim > 0.14f)
            {
                vecScores.Add((id, sim));
            }
        }
        vecScores.Sort((a, b) => a.Sim != b.Sim ? b.Sim.CompareTo(a.Sim) : string.CompareOrdinal(a.Id, b.Id));
        var vecRanks = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var index = 0; index < vecScores.Count && index < 30; index++)
        {
            vecRanks[vecScores[index].Id] = index + 1;
        }

        // 3. Reciprocal Rank Fusion (RRF, k = 60)
        const double k = 60.0;
        var rrfScores = new Dictionary<string, double>(StringComparer.Ordinal);
        var allCandidates = new HashSet<string>(bm25Ranks.Keys, StringComparer.Ordinal);
        allCandidates.UnionWith(vecRanks.Keys);
        foreach (var id in allCandidates)
        {
            var s = 0.0;
            if (bm25Ranks.TryGetValue(id, out var bm25Rank)) s += 1.0 / (k + bm25Rank);
            if (vecRanks.TryGetValue(id, out var vecRank)) s += 1.0 / (k + vecRank);
            rrfScores[id] = s;
        }

        // 4. HippoRAG 2 Personalized PageRank (2-hop associative diffusion over edges)
        var pprScores = new Dictionary<string, double>(rrfScores);
        const double damping = 0.35;
        for (var hop = 0; hop < 2; hop++)
        {
            var nextScores = new Dictionary<string, double>(rrfScores);
            foreach (var (src, score) in pprScores)
            {
                if (!(score > 0.002)) continue;
                if (!_cachedAdjacency.TryGetValue(src, out var neighbors) || neighbors.Count == 0) continue;
                var totalWeight = 0.0;
                foreach (var (_, weight) in neighbors) totalWeight += weight;
                if (!(totalWeight > 0)) continue;
                foreach (var (dst, weight) in neighbors)
                {
                    nextScores.TryGetValue(dst, out var existing);
                    nextScores[dst] = existing + damping * score * (weight / totalWeight);
                }
            }
            pprScores = nextScores;
        }

        // 5. Rank & filter
        var hits = new List<GalaxySearchHit>();
        foreach (var (id, score) in pprScores)
        {
            if (!nodeById.TryGetValue(id, out var node)) continue;
            if (excludingRoomId is not null && node.RoomId == excludingRoomId) continue;
            var lexical = bm25Ranks.ContainsKey(id);
            var semantic = vecRanks.ContainsKey(id);
            var sourceTag = lexical && semantic ? "精准+语义"
                : lexical ? "关键词命中"
                : semantic ? "语义召回"
                : "星轨关联";
            hits.Add(new GalaxySearchHit { Node = node, Score = score, MatchSource = sourceTag });
        }

        hits.Sort((a, b) => a.Score != b.Score ? b.Score.CompareTo(a.Score) : string.CompareOrdinal(a.Id, b.Id));
        return hits.Take(limit).ToList();
    }

    // The Swift "SQLite Search Helpers" (bindText / readText / readOptionalText) are covered by the
    // LocalSQLite infrastructure (Rows + SqlValue binding + static column readers).
}
