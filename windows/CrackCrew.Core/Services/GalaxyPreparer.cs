namespace CrackCrew.Core;

// MARK: - Prepared Graph

public sealed record PreparedGraph(ulong Sequence, ValueList<PreparedGraph.Row> Rows, ValueList<GalaxyEdge> Edges, ValueList<GalaxyCluster> Clusters)
{
    /// Swift struct semantics: the cluster fields are `var` and the layout pass mutates its own
    /// working copies (Clone), so equality must compare tokens and vectors element by element.
    public sealed class Draft : IEquatable<PreparedGraph.Draft>
    {
        public required string Id { get; init; }
        public required GalaxyNodeKind Kind { get; init; }
        public required string Title { get; init; }
        public required string Summary { get; init; }
        public required string Body { get; init; }
        public string? RoomId { get; init; }
        public string? FilePath { get; init; }
        public required DateTimeOffset UpdatedAt { get; init; }
        public required List<string> Tokens { get; init; }
        public required float[] Vector { get; init; }
        public string ClusterId { get; set; } = "c-general";
        public string ClusterLabel { get; set; } = "核心记忆";
        public double Importance { get; set; } = 1.0;

        public bool Equals(PreparedGraph.Draft? other) => other is not null
            && Id == other.Id
            && Kind == other.Kind
            && Title == other.Title
            && Summary == other.Summary
            && Body == other.Body
            && RoomId == other.RoomId
            && FilePath == other.FilePath
            && UpdatedAt.Equals(other.UpdatedAt)
            && Tokens.SequenceEqual(other.Tokens, StringComparer.Ordinal)
            && Vector.SequenceEqual(other.Vector)
            && ClusterId == other.ClusterId
            && ClusterLabel == other.ClusterLabel
            && Importance.Equals(other.Importance);

        public override bool Equals(object? obj) => Equals(obj as PreparedGraph.Draft);

        public override int GetHashCode() => HashCode.Combine(Id, Kind, UpdatedAt);

        /// The Swift value copy: a shallow clone; token lists and vectors are never mutated.
        public PreparedGraph.Draft Clone() => (PreparedGraph.Draft)MemberwiseClone();
    }

    public sealed record Row(PreparedGraph.Draft Draft, GalaxyNode Node);
}

public sealed class GalaxyPreparer : AsyncActor
{
    // WIN: the Swift initializer receives the WorkspaceManager. That module is ported separately and
    // cannot be constructed with a root override, so the preparer takes the workspace root it reads
    // (workspace.rootURL) and walks the same layout: MEMORY.md, Skills/<name>/SKILL.md, Tasks/<folder>.
    public GalaxyPreparer(string rootURL)
    {
        _rootURL = rootURL;
    }

    private readonly string _rootURL;
    private Dictionary<Guid, List<PreparedGraph.Draft>> _indexedRooms = [];
    private (string Text, List<PreparedGraph.Draft> Drafts)? _indexedMemory;
    private Dictionary<string, (DateTimeOffset Modified, PreparedGraph.Draft Draft)> _indexedSkills =
        new(StringComparer.Ordinal);
    private SemanticCache? _semanticCache;
    private ulong _preparationSequence;

    private string SharedSkillsURL => Paths.Append(_rootURL, "Skills");

    private string GlobalMemoryPath => Paths.Append(_rootURL, "MEMORY.md");

    // MARK: - Ingestion, Incremental Graph, and Community Clustering

    private sealed class SemanticCache
    {
        public SemanticCache(List<string> ids, List<List<string>> sourceTokens, List<float[]> vectors,
            List<List<string>> keywords, Dictionary<string, List<int>> postings, List<List<(int, double)>> neighbors)
        {
            Ids = ids;
            SourceTokens = sourceTokens;
            Vectors = vectors;
            Keywords = keywords;
            Postings = postings;
            Neighbors = neighbors;
        }

        public readonly List<string> Ids;
        public List<List<string>> SourceTokens;
        public List<float[]> Vectors;
        public List<List<string>> Keywords;
        public Dictionary<string, List<int>> Postings;
        public List<List<(int, double)>> Neighbors;
    }

    public Task<PreparedGraph> PrepareGraph(IReadOnlyList<TaskRoom> rooms, HashSet<Guid>? changedRoomIDs,
        HashSet<string> invalidatedPaths, bool forceFileRefresh) => Exclusive(() =>
    {
        _preparationSequence++;
        var changedPaths = new HashSet<string>(StringComparer.Ordinal);
        foreach (var path in invalidatedPaths)
        {
            var relative = RelativePath(path, _rootURL);
            if (relative is not null) changedPaths.Add(relative);
        }
        var drafts = new List<PreparedGraph.Draft>();

        // 1. Index Global Long-Term Memory (split by markdown headings / bullets into semantic memory stars)
        var memoryText = ReadGlobalMemory();
        if (_indexedMemory is { } memoryCache && memoryCache.Text == memoryText)
        {
            drafts.AddRange(memoryCache.Drafts);
        }
        else
        {
            var memoryNodes = new List<PreparedGraph.Draft>();
            var memorySections = SplitMemoryIntoUnits(memoryText);
            for (var index = 0; index < memorySections.Count; index++)
            {
                var section = memorySections[index];
                var full = $"{section.Title}\n{section.Body}";
                var toks = GalaxySearchText.ExtractTokens(full);
                memoryNodes.Add(new PreparedGraph.Draft
                {
                    Id = $"mem-{index}",
                    Kind = GalaxyNodeKind.Memory,
                    Title = section.Title,
                    Summary = Text.Prefix(section.Body, 180),
                    Body = section.Body,
                    RoomId = null,
                    FilePath = GlobalMemoryPath,
                    UpdatedAt = Dates.Now,
                    Tokens = toks,
                    Vector = GalaxySearchText.ComputeSemanticVector(full, toks),
                    Importance = 1.55
                });
            }

            _indexedMemory = (memoryText, memoryNodes);
            drafts.AddRange(memoryNodes);
        }

        // 2. Index Shared Skills (~/GlassCrew/Skills/*/SKILL.md)
        var skillNames = ListSharedSkillNames();
        var currentSkillNames = new HashSet<string>(skillNames, StringComparer.Ordinal);
        _indexedSkills = _indexedSkills.Where(pair => currentSkillNames.Contains(pair.Key))
            .ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal);
        foreach (var skillName in skillNames)
        {
            var skillURL = Paths.Append(SharedSkillsURL, skillName, "SKILL.md");
            var modified = TryModificationDate(skillURL) ?? DateTimeOffset.MinValue;
            if (!forceFileRefresh && !IsInvalidated($"Skills/{skillName}/SKILL.md", changedPaths)
                && _indexedSkills.TryGetValue(skillName, out var cached) && cached.Modified == modified)
            {
                drafts.Add(cached.Draft);
                continue;
            }
            var raw = TryReadText(skillURL);
            var desc = ExtractSkillDescription(raw) ?? "全员共享技能";
            var full = $"{skillName}\n{desc}\n{Text.Prefix(raw, 1500)}";
            var toks = GalaxySearchText.ExtractTokens(full);
            var node = new PreparedGraph.Draft
            {
                Id = $"skill-{skillName}",
                Kind = GalaxyNodeKind.Skill,
                Title = skillName,
                Summary = desc,
                Body = Text.Prefix(raw, 2500),
                RoomId = null,
                FilePath = skillURL,
                UpdatedAt = modified,
                Tokens = toks,
                Vector = GalaxySearchText.ComputeSemanticVector(full, toks),
                Importance = 1.35
            };
            _indexedSkills[skillName] = (modified, node);
            drafts.Add(node);
        }

        // 3. Index Task Rooms & Workspace Documents
        var readableExts = new HashSet<string>(StringComparer.Ordinal)
        {
            "md", "txt", "json", "csv", "swift", "py", "ts", "js", "html", "yaml", "yml", "toml"
        };
        var ignoredFiles = new HashSet<string>(StringComparer.Ordinal)
        {
            "AGENTS.md", "GEMINI.md", "CLAUDE.md", ".DS_Store"
        };

        var roomIDs = new HashSet<Guid>(rooms.Select(room => room.Id));
        _indexedRooms = _indexedRooms.Where(pair => roomIDs.Contains(pair.Key))
            .ToDictionary(pair => pair.Key, pair => pair.Value);
        foreach (var room in rooms)
        {
            if (changedRoomIDs is not null && !changedRoomIDs.Contains(room.Id)
                && _indexedRooms.TryGetValue(room.Id, out var unchanged))
            {
                drafts.AddRange(unchanged);
                continue;
            }
            var former = _indexedRooms.TryGetValue(room.Id, out var existing)
                ? existing
                : new List<PreparedGraph.Draft>();
            var previousDocs = former.Skip(1).ToDictionary(draft => draft.Id, draft => draft);
            var roomDrafts = new List<PreparedGraph.Draft>();
            var dir = RoomDirectory(room);
            var briefURL = Paths.Append(dir, "notes", "BRIEF.md");
            var briefText = TryReadText(briefURL);
            var msgDigest = string.Join("\n", Enumerable.Reverse(room.Messages)
                .Where(message => message.SenderType != MessageSenderType.System && !message.IsStreaming)
                .Take(8)
                .Reverse()
                .Select(message => $"{message.SenderName}: {Text.Prefix(message.Content, 280)}"));

            var roomBody = string.Join("\n\n", new[] { briefText, msgDigest }.Where(part => part.Length > 0));
            string roomSummary;
            if (briefText.Length > 0)
            {
                roomSummary = CleanOneLine(briefText, 180);
            }
            else
            {
                var last = room.Messages.LastOrDefault(message => message.SenderType != MessageSenderType.System);
                roomSummary = last is null
                    ? $"任务工作区（{room.Messages.Count} 条记录）"
                    : CleanOneLine(last.Content, 180);
            }

            var full = $"{room.Title}\n{roomBody}";
            var toks = GalaxySearchText.ExtractTokens(full);
            var roomNodeId = GalaxyRAGEngine.RoomNodeID(room.Id);
            roomDrafts.Add(new PreparedGraph.Draft
            {
                Id = roomNodeId,
                Kind = GalaxyNodeKind.Task,
                Title = room.Title,
                Summary = roomSummary,
                Body = Text.Prefix(roomBody, 4000),
                RoomId = GalaxyRAGEngine.UuidString(room.Id),
                FilePath = dir,
                UpdatedAt = room.UpdatedAt,
                Tokens = toks,
                Vector = GalaxySearchText.ComputeSemanticVector(full, toks),
                Importance = 1.30 + Math.Min(0.5, room.Messages.Count * 0.03)
            });

            // Index files inside room folder
            var docDrafts = new List<PreparedGraph.Draft>();
            foreach (var fileURL in EnumerateVisibleFiles(dir))
            {
                var name = Paths.FileName(fileURL);
                if (ignoredFiles.Contains(name)) continue;
                var rel = RelativePath(fileURL, dir);
                if (rel is null) continue;
                var id = $"doc-{room.FolderName}-{rel}";
                var date = TryModificationDate(fileURL) ?? room.UpdatedAt;
                if (!forceFileRefresh && !IsInvalidated($"Tasks/{room.FolderName}/{rel}", changedPaths)
                    && previousDocs.TryGetValue(id, out var cachedDoc)
                    && date == cachedDoc.UpdatedAt
                    && former.Count > 0 && former[0].Title == room.Title)
                {
                    docDrafts.Add(cachedDoc);
                    continue;
                }

                var ext = Paths.Extension(fileURL).ToLowerInvariant();
                var contentText = "";
                if (readableExts.Contains(ext) && (Paths.FileSize(fileURL) ?? 0) < 256_000)
                {
                    contentText = TryReadText(fileURL);
                }
                var summary = contentText.Length == 0 ? $"任务「{room.Title}」附件文件" : CleanOneLine(contentText, 160);
                var docFull = $"{name} {room.Title}\n{Text.Prefix(contentText, 2000)}";
                var docToks = GalaxySearchText.ExtractTokens(docFull);
                docDrafts.Add(new PreparedGraph.Draft
                {
                    Id = id,
                    Kind = GalaxyNodeKind.Doc,
                    Title = name,
                    Summary = summary,
                    Body = Text.Prefix(contentText, 3500),
                    RoomId = GalaxyRAGEngine.UuidString(room.Id),
                    FilePath = fileURL,
                    UpdatedAt = date,
                    Tokens = docToks,
                    Vector = GalaxySearchText.ComputeSemanticVector(docFull, docToks),
                    Importance = name == "BRIEF.md" ? 1.25 : 0.95
                });
            }
            docDrafts.Sort((a, b) => string.CompareOrdinal(a.Id, b.Id));
            roomDrafts.AddRange(docDrafts);
            _indexedRooms[room.Id] = roomDrafts;
            drafts.AddRange(roomDrafts);
        }

        // 4. Build Structural + Semantic Edges (LightRAG incremental edge construction)
        var edges = new List<GalaxyEdge>();
        var edgeSet = new HashSet<(string First, string Second)>();
        void AddEdge(string a, string b, double weight, string relation)
        {
            if (a == b) return;
            var (first, second) = string.CompareOrdinal(a, b) < 0 ? (a, b) : (b, a);
            if (edgeSet.Add((first, second)))
            {
                edges.Add(new GalaxyEdge { SourceId = a, TargetId = b, Weight = weight, Relation = relation });
            }
        }

        // 4a. Room <-> Doc structural edges
        foreach (var d in drafts)
        {
            if (d.Kind != GalaxyNodeKind.Doc) continue;
            if (d.RoomId is { } rid)
            {
                AddEdge($"room-{rid}", d.Id, 0.92, "产出文档");
            }
        }

        var semanticNeighbors = UpdateSemanticNeighbors(drafts);
        for (var i = 0; i < semanticNeighbors.Count; i++)
        {
            foreach (var (j, similarity) in semanticNeighbors[i])
            {
                AddEdge(drafts[i].Id, drafts[j].Id, similarity, "语义关联");
            }
        }

        // 5. Hierarchical Community Clustering (Groups nodes into 4–16 Apple Maps Nebulae Clusters)
        var degreeMap = new Dictionary<string, int>(StringComparer.Ordinal);
        foreach (var e in edges)
        {
            degreeMap[e.SourceId] = degreeMap.TryGetValue(e.SourceId, out var sourceDegree) ? sourceDegree + 1 : 1;
            degreeMap[e.TargetId] = degreeMap.TryGetValue(e.TargetId, out var targetDegree) ? targetDegree + 1 : 1;
        }

        var (clusteredDrafts, clusters, positions) = ComputeHierarchicalGalaxyLayout(drafts, edges, degreeMap);

        var rows = clusteredDrafts.Select(draft =>
        {
            var (posX, posY) = positions.TryGetValue(draft.Id, out var position) ? position : (0.0, 0.0);
            var node = new GalaxyNode
            {
                Id = draft.Id,
                Kind = draft.Kind,
                Title = draft.Title,
                Summary = draft.Summary,
                RoomId = draft.RoomId,
                FilePath = draft.FilePath,
                ClusterId = draft.ClusterId,
                ClusterLabel = draft.ClusterLabel,
                PosX = posX,
                PosY = posY,
                Importance = draft.Importance,
                UpdatedAt = draft.UpdatedAt,
                Degree = degreeMap.TryGetValue(draft.Id, out var degree) ? degree : 0
            };
            return new PreparedGraph.Row(draft, node);
        }).ToList();
        return Task.FromResult(new PreparedGraph(
            _preparationSequence,
            new ValueList<PreparedGraph.Row>(rows),
            new ValueList<GalaxyEdge>(edges),
            new ValueList<GalaxyCluster>(clusters)));
    });

    private static bool IsInvalidated(string relativePath, IReadOnlySet<string> paths)
    {
        var candidate = relativePath;
        while (paths.Count > 0 && candidate.Length > 0)
        {
            if (paths.Contains(candidate)) return true;
            var separator = candidate.LastIndexOfAny(['/', '\\']);
            candidate = separator <= 0 ? "" : candidate[..separator];
        }
        return false;
    }

    private List<List<(int Index, double Similarity)>> UpdateSemanticNeighbors(List<PreparedGraph.Draft> drafts)
    {
        var ids = drafts.Select(draft => draft.Id).ToList();
        var count = ids.Count;

        SemanticCache cache;
        var sources = new HashSet<int>();
        if (_semanticCache is { } previous && previous.Ids.SequenceEqual(ids, StringComparer.Ordinal))
        {
            cache = previous;
            _semanticCache = null;
            var changed = new List<int>();
            for (var index = 0; index < drafts.Count; index++)
            {
                if (!drafts[index].Tokens.SequenceEqual(cache.SourceTokens[index], StringComparer.Ordinal)
                    || !drafts[index].Vector.SequenceEqual(cache.Vectors[index]))
                {
                    changed.Add(index);
                }
            }
            foreach (var index in changed)
            {
                var former = new HashSet<string>(cache.Keywords[index], StringComparer.Ordinal);
                var updated = GalaxySearchText.FirstDistinctTerms(drafts[index].Tokens, 25);
                var newer = new HashSet<string>(updated, StringComparer.Ordinal);
                sources.Add(index);
                if (count <= 300)
                {
                    sources.UnionWith(Enumerable.Range(0, drafts.Count));
                }
                else
                {
                    // A changed vector can also affect the fallback neighborhood of nearby nodes.
                    var lower = Math.Max(0, index - 14);
                    var upper = Math.Min(Math.Min(count, 1800), index + 16);
                    if (lower < upper) sources.UnionWith(Enumerable.Range(lower, upper - lower));
                }
                foreach (var word in former.Union(newer))
                {
                    cache.Postings.TryGetValue(word, out var posting);
                    var before = posting is null ? [] : new List<int>(posting);
                    var removed = !newer.Contains(word);
                    var added = !former.Contains(word);
                    if (removed) posting?.RemoveAll(item => item == index);
                    if (added)
                    {
                        if (posting is null)
                        {
                            posting = [];
                            cache.Postings[word] = posting;
                        }
                        posting.Add(index);
                        posting.Sort();
                    }
                    var after = cache.Postings.TryGetValue(word, out var afterList) ? new List<int>(afterList) : [];
                    // A token crossing the frequency cap invalidates both its prior and current sources.
                    if (before.Count <= 80 || after.Count <= 80)
                    {
                        sources.UnionWith(before);
                        sources.UnionWith(after);
                    }
                }
                cache.SourceTokens[index] = drafts[index].Tokens;
                cache.Keywords[index] = updated;
                cache.Vectors[index] = drafts[index].Vector;
            }
        }
        else
        {
            var tokens = drafts.Select(draft => draft.Tokens).ToList();
            var keysets = tokens.Select(tokenList => GalaxySearchText.FirstDistinctTerms(tokenList, 25)).ToList();
            var postings = new Dictionary<string, List<int>>(StringComparer.Ordinal);
            for (var index = 0; index < keysets.Count; index++)
            {
                foreach (var word in keysets[index])
                {
                    if (!postings.TryGetValue(word, out var list))
                    {
                        list = [];
                        postings[word] = list;
                    }
                    list.Add(index);
                }
            }
            cache = new SemanticCache(
                ids,
                tokens,
                drafts.Select(draft => draft.Vector).ToList(),
                keysets,
                postings,
                Enumerable.Range(0, count).Select(_ => new List<(int, double)>()).ToList());
            sources.UnionWith(Enumerable.Range(0, drafts.Count));
        }

        foreach (var i in sources)
        {
            var candidates = new HashSet<int>();
            if (count <= 300)
            {
                candidates.UnionWith(Enumerable.Range(0, drafts.Count));
                candidates.Remove(i);
            }
            else
            {
                foreach (var word in cache.Keywords[i].Take(18))
                {
                    if (cache.Postings.TryGetValue(word, out var postings) && postings.Count <= 80)
                    {
                        candidates.UnionWith(postings.Where(item => item != i));
                    }
                    if (candidates.Count >= 60) break;
                }
                if (candidates.Count == 0 && i < 1800)
                {
                    var lower = Math.Max(0, i - 15);
                    var upper = Math.Min(count, i + 15);
                    candidates.UnionWith(Enumerable.Range(lower, upper - lower));
                    candidates.Remove(i);
                }
            }
            var vector = cache.Vectors[i];
            var scored = new List<(int Index, double Similarity)>();
            foreach (var j in candidates)
            {
                var similarity = GalaxySearchText.DotProduct(vector, cache.Vectors[j]);
                if (similarity >= 0.30f) scored.Add((j, similarity));
            }
            scored.Sort((a, b) => a.Similarity != b.Similarity
                ? b.Similarity.CompareTo(a.Similarity)
                : a.Index.CompareTo(b.Index));
            cache.Neighbors[i] = scored.Take(3).ToList();
        }
        _semanticCache = cache;
        return cache.Neighbors;
    }

    private (List<PreparedGraph.Draft> Drafts, List<GalaxyCluster> Clusters, Dictionary<string, (double X, double Y)> Positions)
        ComputeHierarchicalGalaxyLayout(
            List<PreparedGraph.Draft> drafts,
            List<GalaxyEdge> edges,
            Dictionary<string, int> degreeMap)
    {
        // Swift copies the struct drafts; a shallow clone keeps the cached drafts untouched.
        var outDrafts = drafts.Select(draft => draft.Clone()).ToList();
        if (outDrafts.Count == 0) return ([], [], []);

        // Assign each node to a meaningful cluster:
        // - Global memories -> "c-memory" ("核心记忆")
        // - Shared skills -> "c-skills" ("共享技能")
        // - Tasks & their docs -> clustered by room/topic (merges small singletons into top keyword communities when many rooms exist)
        var roomTitleByNodeID = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var draft in outDrafts)
        {
            if (draft.Kind != GalaxyNodeKind.Task) continue;
            if (!roomTitleByNodeID.ContainsKey(draft.Id)) roomTitleByNodeID[draft.Id] = draft.Title;
        }
        var clusterBuckets = new Dictionary<string, (string Label, List<int> Indices)>(StringComparer.Ordinal);

        for (var i = 0; i < outDrafts.Count; i++)
        {
            var d = outDrafts[i];
            string cid;
            string clabel;            switch (d.Kind)
            {
                case GalaxyNodeKind.Memory:
                    cid = "c-memory";
                    clabel = "长期记忆";
                    break;
                case GalaxyNodeKind.Skill:
                    cid = "c-skills";
                    clabel = "共享 Skill";
                    break;
                default:
                    if (d.RoomId is { } rid)
                    {
                        var roomTitle = roomTitleByNodeID.TryGetValue($"room-{rid}", out var title) ? title : d.Title;
                        cid = $"c-room-{Text.Prefix(rid, 8)}";
                        clabel = Text.Prefix(roomTitle, 12);
                    }
                    else
                    {
                        cid = "c-workspace";
                        clabel = "工作区";
                    }
                    break;
            }
            d.ClusterId = cid;
            d.ClusterLabel = clabel;
            if (!clusterBuckets.TryGetValue(cid, out var bucket))
            {
                clusterBuckets[cid] = (clabel, [i]);
            }
            else
            {
                bucket.Indices.Add(i);
            }
        }

        // If clusters exceed 16 (e.g. hundreds of historical rooms), merge smallest tail clusters by dominant token
        // so L0 Macro Galaxy view ALWAYS stays clean (8–18 nebulae even at 50,000 stars!)
        var orderedClusters = clusterBuckets
            .Select(pair => (Id: pair.Key, Label: pair.Value.Label, Indices: pair.Value.Indices))
            .OrderByDescending(bucket => bucket.Indices.Count)
            .ThenBy(bucket => bucket.Id, StringComparer.Ordinal)
            .ToList();

        if (orderedClusters.Count > 16)
        {
            var head = orderedClusters.Take(15).ToList();
            var tailIndices = orderedClusters.Skip(15).SelectMany(bucket => bucket.Indices).ToList();
            foreach (var idx in tailIndices)
            {
                outDrafts[idx].ClusterId = "c-archive";
                outDrafts[idx].ClusterLabel = "归档星云";
            }
            head.Add((Id: "c-archive", Label: "归档星云", Indices: tailIndices));
            orderedClusters = head;
        }

        // Place clusters on a graceful golden-angle galaxy spiral in world coordinates [-1000...1000]
        const double goldenAngle = 2.399963229728653;
        var clusters = new List<GalaxyCluster>();
        var positions = new Dictionary<string, (double X, double Y)>(StringComparer.Ordinal);

        for (var cIdx = 0; cIdx < orderedClusters.Count; cIdx++)
        {
            var bucket = orderedClusters[cIdx];
            var bucketCount = bucket.Indices.Count;
            var clusterRadius = Math.Max(72.0, Math.Min(260.0, 52.0 + Math.Sqrt(bucketCount) * 34.0));
            var spiralDist = cIdx == 0 ? 0.0 : (175.0 + Math.Sqrt(cIdx) * 165.0);
            var angle = cIdx * goldenAngle + 0.45;
            var cx = Math.Cos(angle) * spiralDist;
            var cy = Math.Sin(angle) * spiralDist * 0.78;

            clusters.Add(new GalaxyCluster
            {
                Id = bucket.Id,
                Label = bucket.Label,
                ColorIndex = cIdx % 6,
                CenterX = cx,
                CenterY = cy,
                Radius = clusterRadius,
                NodeCount = bucketCount
            });

            // Sort nodes inside cluster by importance + degree so main stars sit near the nebula core
            var sortedIndices = bucket.Indices
                .OrderByDescending(idx =>
                {
                    var draft = outDrafts[idx];
                    return draft.Importance + (degreeMap.TryGetValue(draft.Id, out var degree) ? degree : 0) * 0.15;
                })
                .ThenBy(idx => outDrafts[idx].Id, StringComparer.Ordinal)
                .ToList();

            for (var localIdx = 0; localIdx < sortedIndices.Count; localIdx++)
            {
                var nodeIdx = sortedIndices[localIdx];
                double r;
                double theta;
                if (localIdx == 0)
                {
                    r = 0.0;
                    theta = 0.0;
                }
                else
                {
                    var frac = Math.Sqrt(localIdx / (double)Math.Max(1, sortedIndices.Count));
                    r = 26.0 + frac * (clusterRadius - 22.0);
                    theta = localIdx * goldenAngle + cIdx * 0.7;
                }
                var nx = cx + Math.Cos(theta) * r;
                var ny = cy + Math.Sin(theta) * r;
                positions[outDrafts[nodeIdx].Id] = (nx, ny);
                outDrafts[nodeIdx].Importance +=
                    (degreeMap.TryGetValue(outDrafts[nodeIdx].Id, out var degree) ? degree : 0) * 0.12;
            }
        }

        return (outDrafts, clusters, positions);
    }

    // MARK: - Markdown and Text Extraction

    private List<(string Title, string Body)> SplitMemoryIntoUnits(string text)
    {
        var lines = text.Split('\n');
        var units = new List<(string Title, string Body)>();
        var currentTitle = "全局核心偏好";
        var currentBody = new List<string>();

        foreach (var line in lines)
        {
            var trimmed = TrimSpaces(line);
            if (trimmed.HasPrefix("#"))
            {
                if (currentBody.Count > 0)
                {
                    units.Add((currentTitle, string.Join("\n", currentBody)));
                    currentBody.Clear();
                }
                currentTitle = trimmed.TrimStart('#', ' ');
            }
            else if (trimmed.HasPrefix("- ") && Text.Count(trimmed) > 10)
            {
                // Split rich bullet preferences into individual memory stars
                var cleanBullet = Text.DropFirst(trimmed, 2);
                var parts = SplitColonOnce(cleanBullet);
                if (parts is { } pair)
                {
                    units.Add(pair);
                }
                else
                {
                    currentBody.Add(cleanBullet);
                }
            }
            else if (trimmed.Length > 0)
            {
                currentBody.Add(trimmed);
            }
        }
        if (currentBody.Count > 0)
        {
            units.Add((currentTitle, string.Join("\n", currentBody)));
        }
        return units.Count == 0 ? [("全局长期记忆", text)] : units;
    }

    private static string? ExtractSkillDescription(string markdown)
    {
        foreach (var line in markdown.Split('\n').Where(part => part.Length > 0).Take(15))
        {
            var s = TrimSpaces(line);
            if (s.Lowercased().HasPrefix("description:"))
            {
                return TrimSpacesAndQuotes(Text.DropFirst(s, 12));
            }
        }
        return null;
    }

    private static string CleanOneLine(string text, int limit)
    {
        var compact = text.Replace("\n", " ").Replace("  ", " ").Trim();
        return Text.Prefix(compact, limit);
    }

    /// `cleanBullet.split(separator: "：", maxSplits: 1)` — empty subsequences omitted.
    private static (string Title, string Body)? SplitColonOnce(string text)
    {
        var separator = text.IndexOf('：');
        if (separator < 0) return null;
        var title = text[..separator];
        var body = text[(separator + 1)..];
        return title.Length == 0 || body.Length == 0 ? null : (title, body);
    }

    // trimmingCharacters(in: .whitespaces) — tab and Unicode space separators (a CRLF tail is
    // whitespace on this platform too, so char.IsWhiteSpace stands in for the set).
    private static string TrimSpaces(string text)
    {
        var start = 0;
        var end = text.Length;
        while (start < end && char.IsWhiteSpace(text[start])) start++;
        while (end > start && char.IsWhiteSpace(text[end - 1])) end--;
        return text[start..end];
    }

    /// trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"'")))
    private static string TrimSpacesAndQuotes(string text)
    {
        var start = 0;
        var end = text.Length;
        while (start < end && (char.IsWhiteSpace(text[start]) || text[start] is '"' or '\'')) start++;
        while (end > start && (char.IsWhiteSpace(text[end - 1]) || text[end - 1] is '"' or '\'')) end--;
        return text[start..end];
    }

    // MARK: - Workspace access (WorkspaceManager stand-ins)

    // The Swift preparer calls WorkspaceManager for the data layout. The Windows WorkspaceManager is
    // ported separately; these private helpers read the same layout from the root until it lands.

    private string ReadGlobalMemory()
    {
        try
        {
            return File.ReadAllText(GlobalMemoryPath);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            return "";
        }
    }

    private List<string> ListSharedSkillNames()
    {
        var names = new List<string>();
        string[] entries;
        try
        {
            entries = Directory.GetDirectories(SharedSkillsURL);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            return names;
        }
        foreach (var entry in entries)
        {
            var name = Paths.FileName(entry);
            if (name.StartsWith('.')) continue;
            if (File.Exists(Paths.Append(entry, "SKILL.md"))) names.Add(name);
        }
        names.Sort(StringComparer.Ordinal);
        return names;
    }

    private string RoomDirectory(TaskRoom room) => Paths.Append(_rootURL, "Tasks", room.FolderName);

    /// WorkspaceManager.relativePath(of:inside:) — POSIX-style separators, like the macOS original,
    /// so the hardcoded invalidation keys ("Skills/<name>/SKILL.md") and doc ids stay in Swift form.
    private static string? RelativePath(string file, string directory)
    {
        var fullFile = Path.GetFullPath(file);
        var fullDirectory = Path.TrimEndingDirectorySeparator(Path.GetFullPath(directory));
        var prefix = fullDirectory + Path.DirectorySeparatorChar;
        if (fullFile.HasPrefix(prefix)) return fullFile[prefix.Length..].Replace('\\', '/');
        var resolvedFile = Paths.RealPath(fullFile);
        var resolvedPrefix = Paths.RealPath(fullDirectory) + Path.DirectorySeparatorChar;
        return resolvedFile.HasPrefix(resolvedPrefix) ? resolvedFile[resolvedPrefix.Length..].Replace('\\', '/') : null;
    }

    /// `try? String(contentsOf:encoding:.utf8)) ?? ""` — a file that fails to read indexes as empty.
    private static string TryReadText(string path)
    {
        try
        {
            return File.ReadAllText(path);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            return "";
        }
    }

    private static DateTimeOffset? TryModificationDate(string path)
    {
        try
        {
            var utc = new FileInfo(path).LastWriteTimeUtc;
            return new DateTimeOffset(utc.Ticks, TimeSpan.Zero);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            return null;
        }
    }

    // fm.enumerator(at:options:[.skipsHiddenFiles]) — dot-prefixed and hidden entries are skipped at
    // every depth; the doc drafts are sorted by id afterwards, so the visit order does not matter.
    private static List<string> EnumerateVisibleFiles(string directory)
    {
        var files = new List<string>();
        CollectVisibleFiles(directory, files);
        return files;
    }

    private static void CollectVisibleFiles(string directory, List<string> files)
    {
        string[] children;
        try
        {
            children = Directory.GetFileSystemEntries(directory);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            return;
        }
        foreach (var child in children)
        {
            var name = Paths.FileName(child);
            if (name.StartsWith('.')) continue;
            FileAttributes attributes;
            try
            {
                attributes = File.GetAttributes(child);
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                continue;
            }
            if (attributes.HasFlag(FileAttributes.Hidden) || attributes.HasFlag(FileAttributes.ReparsePoint)) continue;
            if (attributes.HasFlag(FileAttributes.Directory)) CollectVisibleFiles(child, files);
            else files.Add(child);
        }
    }
}
