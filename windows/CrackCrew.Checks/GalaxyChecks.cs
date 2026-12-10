using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Ports of GalaxyActorChecks.swift, the Galaxy half of PerformanceChecks.swift (the workspace
/// inventory assertions belong to the WorkspaceManager port) and the Galaxy checks inside
/// RegressionChecks.swift. Each check builds a fresh fixture root so every galaxy.db is isolated.
/// </summary>
[Checks("Galaxy")]
public static class GalaxyChecks
{
    private static string Fixture()
    {
        var root = Path.Combine(Path.GetTempPath(), "crackcrew-galaxy-" + Guid.NewGuid().ToString("N")[..12]);
        Directory.CreateDirectory(root);
        return root;
    }

    private static void DeleteFixture(string root)
    {
        try { Directory.Delete(root, true); } catch { }
    }

    private static TaskRoom Room(string title, string folderName) => new() { Title = title, FolderName = folderName };

    private static void EqualSequence<T>(IEnumerable<T> actual, IEnumerable<T> expected, string message)
        => Check.True(actual.SequenceEqual(expected), message);

    /// GalaxyActorChecks.testGalaxyPublicationDiscardsOvertakenPreparations
    [Check("Galaxy: publication discards overtaken preparations")]
    public static async Task PublicationDiscardsOvertakenPreparations()
    {
        var root = Fixture();
        try
        {
            var dbURL = Paths.Append(root, "galaxy.db");
            var preparer = new GalaxyPreparer(root);
            var store = new GalaxyIndexStore(dbURL);
            var oldRoom = Room("Old snapshot", "old");
            var currentRoom = Room("Committed snapshot", "committed");
            var finalRoom = Room("Final snapshot", "final");

            var old = await preparer.PrepareGraph([oldRoom], null, new HashSet<string>(), false);
            var current = await preparer.PrepareGraph([currentRoom], null, new HashSet<string>(), false);
            var committed = await store.Publish(current);
            EqualSequence(committed.Nodes.Where(node => node.Kind == GalaxyNodeKind.Task).Select(node => node.Title),
                [currentRoom.Title], "committed task titles");
            var overtaken = await store.Publish(old);
            Check.Equal(committed.Nodes, overtaken.Nodes, "overtaken nodes");
            Check.Equal(committed.IndexedAt, overtaken.IndexedAt, "overtaken indexedAt");

            var olderPending = await preparer.PrepareGraph([oldRoom], null, new HashSet<string>(), false);
            var latestPending = await preparer.PrepareGraph([finalRoom], null, new HashSet<string>(), false);
            var beforePublication = await store.Search("committed", 4, null);
            Check.Equal(currentRoom.Title, beforePublication.FirstOrDefault()?.Node.Title, "search before publication");

            using var db = new LocalSQLite(dbURL);
            db.Run("CREATE TRIGGER test_actor_publish BEFORE INSERT ON nodes BEGIN SELECT RAISE(ABORT, 'test write'); END");
            var failed = await store.Publish(latestPending);
            Check.Equal(committed.Nodes, failed.Nodes, "a failed publish keeps the committed nodes");
            db.Run("DROP TRIGGER test_actor_publish");
            var overtakenAfterFailure = await store.Publish(olderPending);
            Check.Equal(committed.Nodes, overtakenAfterFailure.Nodes, "overtaken after failure");
            Check.Equal(committed.IndexedAt, overtakenAfterFailure.IndexedAt, "indexedAt after failure");

            var reopened = new GalaxyIndexStore(dbURL);
            var persisted = await reopened.CurrentSnapshot();
            EqualSequence(persisted.Nodes.Where(node => node.Kind == GalaxyNodeKind.Task).Select(node => node.Title),
                [currentRoom.Title], "persisted task titles");
            var persistedHits = await reopened.Search("committed", 4, null);
            Check.Equal(currentRoom.Title, persistedHits.FirstOrDefault()?.Node.Title, "persisted search");

            var retry = await preparer.PrepareGraph([finalRoom], null, new HashSet<string>(), false);
            var updated = await store.Publish(retry);
            EqualSequence(updated.Nodes.Where(node => node.Kind == GalaxyNodeKind.Task).Select(node => node.Title),
                [finalRoom.Title], "retry task titles");
        }
        finally { DeleteFixture(root); }
    }

    /// PerformanceChecks.testWorkspaceInventoryAndGalaxyLinks — the Galaxy half. (The macOS check
    /// also exercises workspace.listVisibleFilesAsync, which belongs to the WorkspaceManager port.)
    [Check("Galaxy: rebuild links related rooms")]
    public static async Task RebuildLinksRelatedRooms()
    {
        var root = Fixture();
        try
        {
            var a = Room("年度采购投标预算", "room-a");
            var b = Room("年度采购投标预算", "room-b");
            foreach (var room in new[] { a, b })
            {
                var notes = Paths.Append(root, "Tasks", room.FolderName, "notes");
                Directory.CreateDirectory(notes);
                File.WriteAllText(Paths.Append(notes, "BRIEF.md"), "采购预算 审核合同 procurement schedule common constraints");
            }
            var galaxy = new GalaxyRAGEngine(root);
            var snapshot = await galaxy.RebuildIndexAsync([a, b]);
            Check.True(snapshot.Nodes.Any(node => node.Id == GalaxyRAGEngine.RoomNodeID(a.Id)), "room node indexed");
            var related = await galaxy.RelatedRoomsAsync(a.Id);
            EqualSequence(related.Select(pair => pair.RoomId), new Guid[] { b.Id }, "related rooms");
        }
        finally { DeleteFixture(root); }
    }

    /// RegressionChecks.testSameTimestampGalaxyEdit — an invalidation path must refresh content the
    /// file mtime alone would still consider unchanged.
    [Check("Galaxy: same-timestamp edit refreshes the draft")]
    public static async Task SameTimestampGalaxyEdit()
    {
        var root = Fixture();
        try
        {
            var room = Room("draft", "draft");
            var directory = Paths.Append(root, "Tasks", room.FolderName);
            Directory.CreateDirectory(directory);
            var document = Paths.Append(directory, "draft.txt");
            var engine = new GalaxyRAGEngine(root);
            var epoch = DateTimeOffset.FromUnixTimeSeconds(1_700_000_000);
            (string Text, HashSet<string> Paths)[] rounds =
            [
                ("alpha text", []),
                ("bravo text", [directory])
            ];
            foreach (var (text, paths) in rounds)
            {
                File.WriteAllText(document, text);
                File.SetLastWriteTimeUtc(document, epoch.UtcDateTime);
                var snapshot = await engine.RebuildIndexAsync([room], [room.Id], paths, false);
                Check.Equal(text, snapshot.Nodes.FirstOrDefault(node => node.Title == "draft.txt")?.Summary,
                    "draft.txt summary");
            }
        }
        finally { DeleteFixture(root); }
    }

    /// RegressionChecks.testGalaxyIncrementalDeleteAndRollback
    [Check("Galaxy: incremental delete and rollback")]
    public static async Task IncrementalDeleteAndRollback()
    {
        var root = Fixture();
        try
        {
            var a = Room("Room Alpha", "alpha");
            var b = Room("Room Beta", "beta");
            foreach (var room in new[] { a, b })
            {
                Directory.CreateDirectory(Paths.Append(root, "Tasks", room.FolderName));
            }
            var file = Paths.Append(root, "Tasks", a.FolderName, "report.md");
            File.WriteAllText(file, "Solar project 阳光年度计划");
            var galaxy = new GalaxyRAGEngine(root);
            var original = await galaxy.RebuildIndexAsync([a, b]);
            Check.True(original.Nodes.Any(node => node.Title == "report.md"), "report.md indexed");
            using var db = new LocalSQLite(Paths.Append(root, "galaxy.db"));
            db.Run("CREATE TRIGGER test_failure BEFORE INSERT ON nodes BEGIN SELECT RAISE(ABORT, 'test write'); END");
            var replacement = Paths.Append(root, "Tasks", a.FolderName, "replacement.md");
            File.WriteAllText(replacement, "replacement");
            var failed = await galaxy.RebuildIndexAsync([a, b], [a.Id]);
            Check.Equal(original.Nodes, failed.Nodes, "a failed rebuild keeps the nodes");
            Check.Equal(original.Edges, failed.Edges, "a failed rebuild keeps the edges");
            db.Run("DROP TRIGGER test_failure");
            File.Delete(file);
            var next = await galaxy.RebuildIndexAsync([a, b], [a.Id]);
            Check.False(next.Nodes.Any(node => node.Title == "report.md"), "report.md removed");
            Check.True(next.Nodes.Any(node => node.Title == "replacement.md"), "replacement.md indexed");
            Check.True(next.Nodes.Any(node => node.Title == b.Title), "the beta room is kept");
        }
        finally { DeleteFixture(root); }
    }

    /// RegressionChecks.testGalaxyEdgeIndexKeepsVisibleOrder
    [Check("Galaxy: edge index keeps visible order")]
    public static void EdgeIndexKeepsVisibleOrder()
    {
        var edges = new List<GalaxyEdge>
        {
            new() { SourceId = "b", TargetId = "a", Weight = 1, Relation = "a" },
            new() { SourceId = "b", TargetId = "c", Weight = 1, Relation = "b" },
            new() { SourceId = "a", TargetId = "b", Weight = 1, Relation = "c" }
        };
        var index = new GalaxyEdgeIndex(edges);
        EqualSequence(index.Visible(new HashSet<string> { "a", "b" }), new[] { edges[0], edges[2] }, "visible order");
        EqualSequence(index.Incident("a"), new[] { edges[0], edges[2] }, "incident order");
    }

    /// RegressionChecks.testGalaxyQuadtreeBuildsCoincidentStars
    [Check("Galaxy: quadtree builds coincident stars")]
    public static void QuadtreeBuildsCoincidentStars()
    {
        var bounds = new GalaxyQuadtree.Rect(-20, -20, 20, 20);
        static GalaxyNode Node(string id, double x, double y, double importance) => new()
        {
            Id = id,
            Kind = GalaxyNodeKind.Doc,
            Title = id,
            Summary = "",
            RoomId = null,
            FilePath = null,
            ClusterId = "",
            ClusterLabel = "",
            PosX = x,
            PosY = y,
            Importance = importance,
            UpdatedAt = DateTimeOffset.MinValue,
            Degree = 0
        };
        var overlapping = Enumerable.Range(0, 40).Select(i => Node($"overlap-{i}", 0, 0, i)).ToList();
        var corner = Node("corner", 20, 20, 0);
        var outside = Node("outside", 21, 21, 100);
        var tree = new GalaxyQuadtree(bounds, 4, overlapping.Append(corner).Append(outside).ToList());
        var center = new GalaxyQuadtree.Rect(0, 0, 0, 0);
        EqualSequence(tree.Query(center, 3).Select(node => node.Id),
            new[] { "overlap-39", "overlap-38", "overlap-37" }, "center query");
        Check.True(
            new HashSet<string>(tree.Query(bounds, 100).Select(node => node.Id))
                .SetEquals(overlapping.Select(node => node.Id).Append("corner")),
            "bounds query");
        Check.True(tree.Query(bounds, 0).Count == 0, "limit 0 query is empty");
    }

    /// RegressionChecks.testGalaxyIndexesAndSearchesLongText. The fixture text is Latin except for a
    /// short CJK lead-in, so the asserted term statistics hold under both Apple's dictionary
    /// tokenizer and the Windows bigram model (they only differ on CJK runs).
    [Check("Galaxy: indexes and searches long text")]
    public static async Task IndexesAndSearchesLongText()
    {
        var root = Fixture();
        try
        {
            var room = Room("历史项目", "history");
            var directory = Paths.Append(root, "Tasks", room.FolderName);
            Directory.CreateDirectory(directory);
            var longWords = Enumerable.Range(0, 48).Select(i => $"archive{i}term").ToList();
            var richDocument = Paths.Append(directory, "project-notes.md");
            File.WriteAllText(richDocument, "历史工作记录 " + string.Join(" ", longWords));
            File.WriteAllText(Paths.Append(directory, "before-limit.md"), "nebulafinder");
            File.WriteAllText(Paths.Append(directory, "after-limit.md"), "taillexicon");

            var galaxy = new GalaxyRAGEngine(root);
            var startup = await galaxy.RebuildIndexAsync([room]);
            Check.True(startup.Nodes.Any(node => node.Title == "project-notes.md"), "rich document indexed");
            using var db = new LocalSQLite(Paths.Append(root, "galaxy.db"));
            var indexedTerms = 0;
            db.Rows("SELECT tokens FROM nodes_fts WHERE title = ?", row =>
            {
                var value = LocalSQLite.Text(row, 0);
                indexedTerms = value.Split(' ', StringSplitOptions.RemoveEmptyEntries).Distinct().Count();
            }, SqlValue.Text("project-notes.md"));
            Check.True(indexedTerms > 25, "indexed terms: " + indexedTerms);

            // WIN: NTFS stamps rapid successive writes with a coarse clock, so the rewrite could land
            // on the same mtime the first write got and the incremental cache would keep the old
            // draft. macOS mtimes are precise; give Windows a moment so the stamp really advances.
            Thread.Sleep(50);
            File.WriteAllText(richDocument, "变更后的工作记录 " + string.Join(" ", longWords.AsEnumerable().Reverse()));
            var updated = await galaxy.RebuildIndexAsync([room], [room.Id]);
            Check.True(updated.Nodes.Any(node => node.Title == "project-notes.md" && node.Summary.Contains("archive47term")),
                "updated summary");

            var repeated = Enumerable.Repeat("conference", 32).ToList();
            var query = string.Join(" ", repeated
                .Concat(new[] { "amber", "garden", "budget", "coffee", "planet", "market", "nebulafinder", "taillexicon" })
                .Concat(longWords));
            var hits = await galaxy.SearchAsync(query, 20);
            var lexical = hits.Where(hit => hit.MatchSource == "精准+语义" || hit.MatchSource == "关键词命中").ToList();
            Check.True(lexical.Any(hit => hit.Node.Title == "before-limit.md"), "before-limit.md hit lexically");
            Check.False(lexical.Any(hit => hit.Node.Title == "after-limit.md"), "after-limit.md must not hit lexically");
        }
        finally { DeleteFixture(root); }
    }

    /// RegressionChecks.testIncrementalEdgesMatchRebuild
    [Check("Galaxy: incremental edges match rebuild")]
    public static async Task IncrementalEdgesMatchRebuild()
    {
        var root = Fixture();
        try
        {
            var room = Room("Operations", "operations");
            var directory = Paths.Append(root, "Tasks", room.FolderName);
            Directory.CreateDirectory(directory);
            for (var index = 0; index < 330; index++)
            {
                var content = index < 80
                    ? $"Conference budget circuit annual planning {index}"
                    : $"Expenses supply staff inventory {index}";
                File.WriteAllText(Paths.Append(directory, $"report-{index}.md"), content);
            }
            var incremental = new GalaxyRAGEngine(root);
            await incremental.RebuildIndexAsync([room]);
            var updatedFile = Paths.Append(directory, "report-81.md");
            const string updatedText = "Conference circuit agenda commercial research";
            File.WriteAllText(updatedFile, updatedText);
            var result = await incremental.RebuildIndexAsync([room], [room.Id], new HashSet<string> { updatedFile }, false);
            var clean = new GalaxyRAGEngine(root);
            var rebuilt = await clean.RebuildIndexAsync([room]);
            Check.Equal(updatedText, result.Nodes.FirstOrDefault(node => node.Title == "report-81.md")?.Summary,
                "updated summary");
            Check.Equal(rebuilt.Edges.Count, result.Edges.Count, "edge count");
            for (var i = 0; i < Math.Min(result.Edges.Count, rebuilt.Edges.Count); i++)
            {
                var incrementalEdge = result.Edges[i];
                var rebuiltEdge = rebuilt.Edges[i];
                Check.Equal(incrementalEdge.SourceId, rebuiltEdge.SourceId, $"edge {i} source");
                Check.Equal(incrementalEdge.TargetId, rebuiltEdge.TargetId, $"edge {i} target");
                Check.Equal(incrementalEdge.Relation, rebuiltEdge.Relation, $"edge {i} relation");
                // Weights are float dot products; full and incremental rebuilds may differ by a few ULPs.
                if (Math.Abs(incrementalEdge.Weight - rebuiltEdge.Weight) > 1e-6)
                {
                    throw new Check.CheckFailure(
                        $"Edge weight diverged for {incrementalEdge.SourceId} → {incrementalEdge.TargetId}: "
                        + $"{incrementalEdge.Weight} vs {rebuiltEdge.Weight}");
                }
            }
        }
        finally { DeleteFixture(root); }
    }
}
