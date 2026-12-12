namespace CrackCrew.Core;

/// Combines:
/// 1. SQLite3 FTS5 BM25 (with NLTokenizer Chinese+English word segmentation)
/// 2. 128-d L2-normalized semantic vectors + dot-product cosine similarity
/// 3. Reciprocal Rank Fusion (RRF)
/// 4. Incremental LightRAG-style entity/topic graph + HippoRAG 2 Personalized PageRank (PPR) multi-hop recall
/// 5. Hierarchical community clustering + precomputed spiral galaxy layout for 50,000+ star scalability
public sealed class GalaxyRAGEngine
{
    public static readonly GalaxyRAGEngine Shared = new();

    public static string RoomNodeID(Guid roomID) => $"room-{UuidString(roomID)}";

    /// `UUID().uuidString` — the uppercase hyphenated form used by the macOS data files.
    public static string UuidString(Guid id) => id.ToString("D").ToUpperInvariant();

    private readonly GalaxyPreparer _preparer;
    private readonly GalaxyIndexStore _indexStore;

    public GalaxyRAGEngine() : this(WorkspaceManager.Shared.RootURL) { }

    // WIN: the Swift initializer takes the WorkspaceManager. That module is ported separately and
    // cannot be constructed with a root override, so the engine takes the workspace root URL it
    // needs (workspace.rootURL) directly — checks pass an isolated fixture root this way.
    public GalaxyRAGEngine(string rootURL)
    {
        _preparer = new GalaxyPreparer(rootURL);
        _indexStore = new GalaxyIndexStore(Paths.Append(rootURL, "galaxy.db"));
    }

    public Task<GalaxySnapshot> CurrentSnapshotAsync() => _indexStore.CurrentSnapshot();

    public Task<List<(Guid RoomId, GalaxyNodeKind Kind)>> RelatedRoomsAsync(Guid toRoomID, int limit = 5)
        => _indexStore.RelatedRooms(toRoomID, limit);

    /// Incrementally re-indexes ~/GlassCrew/MEMORY.md, ~/GlassCrew/Skills/, and all TaskRooms & workspace docs.
    public async Task<GalaxySnapshot> RebuildIndexAsync(IReadOnlyList<TaskRoom> rooms,
        HashSet<Guid>? changedRoomIDs = null, HashSet<string>? invalidatedPaths = null,
        bool forceFileRefresh = false)
    {
        var graph = await _preparer
            .PrepareGraph(rooms, changedRoomIDs, invalidatedPaths ?? new HashSet<string>(), forceFileRefresh)
            .ConfigureAwait(false);
        return await _indexStore.Publish(graph).ConfigureAwait(false);
    }

    /// Hybrid Search: SQLite FTS5 BM25 + Cosine Vector + RRF + 2-hop Personalized PageRank diffusion.
    public Task<List<GalaxySearchHit>> SearchAsync(string query, int limit = 10, string? excludingRoomId = null)
    {
        var trimmed = query.Trim();
        if (trimmed.Length == 0) return Task.FromResult(new List<GalaxySearchHit>());
        return _indexStore.Search(trimmed, limit, excludingRoomId);
    }

    /// Automatic orchestrator RAG recall: returns concise historical cross-task bullets (nil if no high-confidence match).
    public async Task<string?> RecallContextBlockAsync(string query, Guid currentRoomId)
    {
        var trimmed = query.Trim();
        if (Text.Count(trimmed) < 4) return null;
        var hits = await SearchAsync(trimmed, 4, UuidString(currentRoomId)).ConfigureAwait(false);
        // Filter out weak noise and global memory (already injected separately)
        var useful = hits.Where(hit => hit.Score >= 0.014 && hit.Node.Kind != GalaxyNodeKind.Memory).Take(3).ToList();
        if (useful.Count == 0) return null;
        var lines = useful.Select(hit =>
        {
            var tag = hit.Node.Kind.DisplayName();
            var pathHint = hit.Node.FilePath is { } path ? $"（路径：{path}）" : "";
            return $"- [{tag}·{hit.MatchSource}] {hit.Node.Title}{pathHint}：{Text.Prefix(hit.Node.Summary, 140)}";
        });
        return string.Join("\n", lines);
    }
}
