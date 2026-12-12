namespace CrackCrew.Core;

// MARK: - Galaxy Knowledge Graph & RAG Data Types

public enum GalaxyNodeKind { Memory, Task, Doc, Skill }

public static class GalaxyNodeKindExtensions
{
    public static string RawValue(this GalaxyNodeKind kind) => kind switch
    {
        GalaxyNodeKind.Memory => "memory",
        GalaxyNodeKind.Task => "task",
        GalaxyNodeKind.Doc => "doc",
        _ => "skill"
    };

    /// `init?(rawValue:)` — nil for an unknown stored name.
    public static GalaxyNodeKind? Parse(string? rawValue) => rawValue switch
    {
        "memory" => GalaxyNodeKind.Memory,
        "task" => GalaxyNodeKind.Task,
        "doc" => GalaxyNodeKind.Doc,
        "skill" => GalaxyNodeKind.Skill,
        _ => null
    };

    public static string DisplayName(this GalaxyNodeKind kind) => kind switch
    {
        GalaxyNodeKind.Memory => "长期记忆",
        GalaxyNodeKind.Task => "任务群",
        GalaxyNodeKind.Doc => "工作文档",
        _ => "共享 Skill"
    };

    public static string BriefDescription(this GalaxyNodeKind kind) => kind switch
    {
        GalaxyNodeKind.Memory => "全局偏好与 MEMORY.md",
        GalaxyNodeKind.Task => "历史任务与对话主星",
        GalaxyNodeKind.Doc => "任务目录产出的文档与代码",
        _ => "已装配的共享技能"
    };

    public static AgentAccent Accent(this GalaxyNodeKind kind) => kind switch
    {
        GalaxyNodeKind.Memory => AgentAccent.Cyan,      // Apple Blue
        GalaxyNodeKind.Task => AgentAccent.Emerald,     // Apple Green
        GalaxyNodeKind.Doc => AgentAccent.Indigo,       // Apple Indigo
        _ => AgentAccent.Amber                          // Apple Orange
    };
}

public sealed record GalaxyNode
{
    public required string Id { get; init; }
    public required GalaxyNodeKind Kind { get; init; }
    public required string Title { get; init; }
    public required string Summary { get; init; }
    public string? RoomId { get; init; }
    public string? FilePath { get; init; }
    public required string ClusterId { get; init; }
    public required string ClusterLabel { get; init; }
    public required double PosX { get; init; }
    public required double PosY { get; init; }
    public required double Importance { get; init; }
    public required DateTimeOffset UpdatedAt { get; init; }
    public required int Degree { get; init; }
}

public sealed record GalaxyEdge
{
    public required string SourceId { get; init; }
    public required string TargetId { get; init; }
    public required double Weight { get; init; }
    public required string Relation { get; init; }
}

public sealed record GalaxyCluster
{
    public required string Id { get; init; }
    public required string Label { get; init; }
    public required int ColorIndex { get; init; }
    public required double CenterX { get; init; }
    public required double CenterY { get; init; }
    public required double Radius { get; init; }
    public required int NodeCount { get; init; }
}

public sealed record GalaxySearchHit
{
    public required GalaxyNode Node { get; init; }
    public required double Score { get; init; }
    /// e.g. "混合检索" / "图谱关联"
    public required string MatchSource { get; init; }

    public string Id => Node.Id;
}

public sealed record GalaxySnapshot(
    ValueList<GalaxyNode> Nodes, ValueList<GalaxyEdge> Edges, ValueList<GalaxyCluster> Clusters, DateTimeOffset IndexedAt);

// MARK: - Spatial Quadtree for 120fps Viewport Culling (10,000+ Nodes)

public sealed class GalaxyQuadtree
{
    public readonly struct Rect
    {
        public Rect(double minX, double minY, double maxX, double maxY)
        {
            MinX = minX;
            MinY = minY;
            MaxX = maxX;
            MaxY = maxY;
        }

        public double MinX { get; }
        public double MinY { get; }
        public double MaxX { get; }
        public double MaxY { get; }

        public bool Contains(double x, double y) => x >= MinX && x <= MaxX && y >= MinY && y <= MaxY;

        public bool Intersects(Rect other)
            => !(other.MinX > MaxX || other.MaxX < MinX || other.MinY > MaxY || other.MaxY < MinY);
    }

    private readonly Rect _bounds;
    private readonly List<GalaxyNode> _items;
    private readonly List<GalaxyQuadtree> _children;
    private readonly bool _isOverflowLeaf;

    public GalaxyQuadtree(Rect bounds, int capacity, IReadOnlyList<GalaxyNode> nodes)
        : this(bounds, Math.Max(1, capacity), nodes, ContainedIndices(bounds, nodes), 0) { }

    private static List<int> ContainedIndices(Rect bounds, IReadOnlyList<GalaxyNode> nodes)
    {
        var indices = new List<int>();
        for (var index = 0; index < nodes.Count; index++)
        {
            if (bounds.Contains(nodes[index].PosX, nodes[index].PosY)) indices.Add(index);
        }
        return indices;
    }

    private GalaxyQuadtree(Rect bounds, int capacity, IReadOnlyList<GalaxyNode> nodes, List<int> indices, int depth)
    {
        _bounds = bounds;
        if (indices.Count <= capacity)
        {
            _items = indices.Select(index => nodes[index]).ToList();
            _children = [];
            _isOverflowLeaf = false;
            return;
        }

        var midX = (bounds.MinX + bounds.MaxX) * 0.5;
        var midY = (bounds.MinY + bounds.MaxY) * 0.5;
        var first = nodes[indices[0]];
        var coincident = indices.Skip(1).All(index => nodes[index].PosX == first.PosX && nodes[index].PosY == first.PosY);
        if (coincident || depth >= 64)
        {
            // A finite leaf also handles coincident stars and coordinates at floating-point precision.
            _items = indices.Select(index => nodes[index]).OrderByDescending(node => node.Importance).ToList();
            _children = [];
            _isOverflowLeaf = true;
            return;
        }

        var quadrants = new[]
        {
            new Rect(bounds.MinX, bounds.MinY, midX, midY),
            new Rect(midX, bounds.MinY, bounds.MaxX, midY),
            new Rect(bounds.MinX, midY, midX, bounds.MaxY),
            new Rect(midX, midY, bounds.MaxX, bounds.MaxY)
        };
        var buckets = new List<int>[quadrants.Length];
        for (var q = 0; q < buckets.Length; q++) buckets[q] = [];
        foreach (var index in indices)
        {
            var node = nodes[index];
            var x = node.PosX <= midX ? 0 : 1;
            var y = node.PosY <= midY ? 0 : 2;
            buckets[x + y].Add(index);
        }
        _items = [];
        _isOverflowLeaf = false;
        _children = [];
        for (var q = 0; q < quadrants.Length; q++)
        {
            if (buckets[q].Count > 0)
            {
                _children.Add(new GalaxyQuadtree(quadrants[q], capacity, nodes, buckets[q], depth + 1));
            }
        }
    }

    public List<GalaxyNode> Query(Rect range, int limit = 260)
    {
        if (limit <= 0) return [];
        var found = new List<GalaxyNode>(Math.Min(limit, 128));
        QueryRecursive(range, found, Math.Min(limit, int.MaxValue / 2) * 2);
        if (found.Count > limit)
        {
            found.Sort((a, b) => b.Importance.CompareTo(a.Importance));
            return found.Take(limit).ToList();
        }
        return found;
    }

    private void QueryRecursive(Rect range, List<GalaxyNode> found, int limit)
    {
        if (!_bounds.Intersects(range) || found.Count >= limit) return;
        if (_children.Count == 0)
        {
            foreach (var item in _items)
            {
                if (!range.Contains(item.PosX, item.PosY)) continue;
                found.Add(item);
                if (_isOverflowLeaf && found.Count >= limit) break;
            }
        }
        else
        {
            foreach (var child in _children)
            {
                child.QueryRecursive(range, found, limit);
            }
        }
    }
}

public sealed class GalaxyEdgeIndex
{
    private readonly List<GalaxyEdge> _edges;
    private readonly Dictionary<string, List<int>> _outgoing = new(StringComparer.Ordinal);
    private readonly Dictionary<string, List<int>> _incoming = new(StringComparer.Ordinal);

    public GalaxyEdgeIndex(IReadOnlyList<GalaxyEdge> edges)
    {
        _edges = [.. edges];
        for (var index = 0; index < _edges.Count; index++)
        {
            var edge = _edges[index];
            if (!_outgoing.TryGetValue(edge.SourceId, out var outgoingList))
            {
                outgoingList = [];
                _outgoing[edge.SourceId] = outgoingList;
            }
            outgoingList.Add(index);
            if (!_incoming.TryGetValue(edge.TargetId, out var incomingList))
            {
                incomingList = [];
                _incoming[edge.TargetId] = incomingList;
            }
            incomingList.Add(index);
        }
    }

    public List<GalaxyEdge> Visible(IReadOnlySet<string> ids)
    {
        var indices = new List<int>();
        foreach (var id in ids)
        {
            if (!_outgoing.TryGetValue(id, out var outgoingList)) continue;
            foreach (var index in outgoingList)
            {
                if (ids.Contains(_edges[index].TargetId)) indices.Add(index);
            }
        }
        indices.Sort();
        return indices.Select(index => _edges[index]).ToList();
    }

    public List<GalaxyEdge> Incident(string id)
    {
        var indices = new List<int>();
        if (_outgoing.TryGetValue(id, out var outgoingList)) indices.AddRange(outgoingList);
        if (_incoming.TryGetValue(id, out var incomingList)) indices.AddRange(incomingList);
        indices.Sort();
        return indices.Select(index => _edges[index]).ToList();
    }
}
