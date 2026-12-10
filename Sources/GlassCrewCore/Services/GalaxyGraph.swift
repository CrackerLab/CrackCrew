import Foundation

// MARK: - Galaxy Knowledge Graph & RAG Data Types

public enum GalaxyNodeKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case memory
    case task
    case doc
    case skill

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .memory: return "长期记忆"
        case .task: return "任务群"
        case .doc: return "工作文档"
        case .skill: return "共享 Skill"
        }
    }

    public var briefDescription: String {
        switch self {
        case .memory: return "全局偏好与 MEMORY.md"
        case .task: return "历史任务与对话主星"
        case .doc: return "任务目录产出的文档与代码"
        case .skill: return "已装配的共享技能"
        }
    }

    public var accent: AgentAccent {
        switch self {
        case .memory: return .cyan      // Apple Blue
        case .task: return .emerald     // Apple Green
        case .doc: return .indigo       // Apple Indigo
        case .skill: return .amber      // Apple Orange
        }
    }
}

public struct GalaxyNode: Identifiable, Hashable, Sendable {
    public let id: String
    public let kind: GalaxyNodeKind
    public let title: String
    public let summary: String
    public let roomId: String?
    public let filePath: String?
    public let clusterId: String
    public let clusterLabel: String
    public let posX: Double
    public let posY: Double
    public let importance: Double
    public let updatedAt: Date
    public let degree: Int
}

public struct GalaxyEdge: Hashable, Sendable {
    public let sourceId: String
    public let targetId: String
    public let weight: Double
    public let relation: String
}

public struct GalaxyCluster: Identifiable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let colorIndex: Int
    public let centerX: Double
    public let centerY: Double
    public let radius: Double
    public let nodeCount: Int
}

public struct GalaxySearchHit: Identifiable, Hashable, Sendable {
    public var id: String { node.id }
    public let node: GalaxyNode
    public let score: Double
    public let matchSource: String // e.g. "混合检索" / "图谱关联"
}

public struct GalaxySnapshot: Sendable {
    public let nodes: [GalaxyNode]
    public let edges: [GalaxyEdge]
    public let clusters: [GalaxyCluster]
    public let indexedAt: Date
}

// MARK: - Spatial Quadtree for 120fps Viewport Culling (10,000+ Nodes)

public final class GalaxyQuadtree: Sendable {
    public struct Rect: Sendable {
        let minX: Double, minY: Double, maxX: Double, maxY: Double

        public init(minX: Double, minY: Double, maxX: Double, maxY: Double) {
            self.minX = minX
            self.minY = minY
            self.maxX = maxX
            self.maxY = maxY
        }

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

    public convenience init(bounds: Rect, capacity: Int = 24, nodes: [GalaxyNode]) {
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

    public func query(in range: Rect, limit: Int = 260) -> [GalaxyNode] {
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

public struct GalaxyEdgeIndex: Sendable {
    private let edges: [GalaxyEdge]
    private let outgoing: [String: [Int]]
    private let incoming: [String: [Int]]

    public init(edges: [GalaxyEdge]) {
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

    public func visible(_ ids: Set<String>) -> [GalaxyEdge] {
        var indices: [Int] = []
        for id in ids {
            for index in outgoing[id, default: []] where ids.contains(edges[index].targetId) {
                indices.append(index)
            }
        }
        return indices.sorted().map { edges[$0] }
    }

    public func incident(to id: String) -> [GalaxyEdge] {
        (outgoing[id, default: []] + incoming[id, default: []]).sorted().map { edges[$0] }
    }
}
