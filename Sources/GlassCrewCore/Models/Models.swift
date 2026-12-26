import Foundation
import SwiftUI

// MARK: - Execution Permission & Sandbox Tier

public enum ExecutionPermissionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case safe   // Read-only plan mode + OS sandbox (Default)
    case auto   // Workspace-write OS sandbox + auto-approve inside task dir (Recommended default)
    case turbo  // Unsandboxed full access (Explicit user opt-in)

    public var id: String { rawValue }

    public var shortTitle: String {
        switch self {
        case .safe: return "安全"
        case .auto: return "自动"
        case .turbo: return "全权"
        }
    }

    /// A queued turn may lose privileges but never gain them from a later selection.
    func limited(to ceiling: Self) -> Self {
        switch (self, ceiling) {
        case (.safe, _), (_, .safe): return .safe
        case (.auto, _), (_, .auto): return .auto
        case (.turbo, .turbo): return .turbo
        }
    }

    public var badgeSubtitle: String {
        switch self {
        case .safe: return "Default · 只读沙盒"
        case .auto: return "Auto · 任务目录沙盒"
        case .turbo: return "Turbo · 无沙盒全权"
        }
    }

    public var description: String {
        switch self {
        case .safe: return "只读分析、出方案与审稿，不修改文件、不执行破坏性命令。"
        case .auto: return "锁死在当前任务子目录沙盒内自动放行读写，适合日常协作与夜间挂机。"
        case .turbo: return "放开目录沙盒与终端限制，可跨目录操作和装包，仅在信任工程任务时开启。"
        }
    }

    public var iconName: String {
        switch self {
        case .safe: return "lock.shield"
        case .auto: return "checkmark.shield"
        case .turbo: return "bolt.shield"
        }
    }
}

// MARK: - Driver & Agent Configuration

public enum DriverType: String, Codable, CaseIterable, Identifiable, Sendable {
    case agyCLI = "agy_cli"
    case codexCLI = "codex_cli"
    case opencodeCLI = "opencode_cli"
    case customCLI = "custom_cli"
    case openAIAPI = "openai_api"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .agyCLI: return "Antigravity CLI (agy)"
        case .codexCLI: return "Codex CLI (codex)"
        case .opencodeCLI: return "OpenCode CLI (opencode)"
        case .customCLI: return "自定义本机 CLI"
        case .openAIAPI: return "OpenAI 兼容 API 直连"
        }
    }

    public var shortBadge: String {
        switch self {
        case .agyCLI: return "agy"
        case .codexCLI: return "codex"
        case .opencodeCLI: return "opencode"
        case .customCLI: return "CLI"
        case .openAIAPI: return "API"
        }
    }

    public var isMonitoredByQuotaView: Bool {
        switch self {
        case .agyCLI, .codexCLI, .opencodeCLI: return true
        case .customCLI, .openAIAPI: return false
        }
    }
}

/// Authentic macOS Dark Mode Apple HIG system accents (preserving legacy raw values for state.json compatibility).
public enum AgentAccent: String, Codable, CaseIterable, Identifiable, Sendable {
    case cyan
    case emerald
    case indigo
    case amber
    case rose
    case purple

    public var id: String { rawValue }

    public var color: Color {
        switch self {
        case .cyan:    return Color(red: 0.039, green: 0.518, blue: 1.000) // Apple System Blue (#0A84FF)
        case .emerald: return Color(red: 0.188, green: 0.820, blue: 0.345) // Apple System Green (#30D158)
        case .indigo:  return Color(red: 0.459, green: 0.451, blue: 1.000) // Vibrant macOS Dark Mode Indigo (#7573FF)
        case .amber:   return Color(red: 1.000, green: 0.624, blue: 0.039) // Apple System Orange (#FF9F0A)
        case .rose:    return Color(red: 1.000, green: 0.271, blue: 0.227) // Apple System Red (#FF453A)
        case .purple:  return Color(red: 0.749, green: 0.353, blue: 0.949) // Apple System Purple (#BF5AF2)
        }
    }

    public var displayName: String {
        switch self {
        case .cyan: return "海蓝"
        case .emerald: return "森绿"
        case .indigo: return "靛蓝"
        case .amber: return "暖橙"
        case .rose: return "珊瑚红"
        case .purple: return "星紫"
        }
    }
}

public struct AgentConfig: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var name: String              // Display name, e.g. "Neon", "GPT 6.2", "DeepSeek"
    public var handle: String            // @handle without @, e.g. "neon", "gpt", "deepseek"
    public var roleSummary: String       // Short capability label for orchestrator routing
    public var driver: DriverType
    public var binaryPath: String        // Optional override; empty = auto-resolve
    public var modelId: String           // e.g. "gemini-4-neon-high", "", "deepseek/deepseek-chat"
    public var reasoningEffort: String? = nil // Optional override: "low", "medium", "high", "xhigh", "max", "ultra"
    public var apiBaseURL: String        // Only for openAIAPI
    public var apiKey: String            // Only for openAIAPI
    public var customJSONEvents: Bool? = nil
    public var customCommandTemplate: String // Only for customCLI, supports {{prompt}}
    public var accent: AgentAccent
    public var canBeOrchestrator: Bool
    public var isEnabled: Bool
    public var isFreeBuiltin: Bool? = nil
    public var userDisabled: Bool? = nil

    public init(id: String, name: String, handle: String, roleSummary: String, driver: DriverType,
                binaryPath: String, modelId: String, reasoningEffort: String? = nil, apiBaseURL: String,
                apiKey: String, customCommandTemplate: String, accent: AgentAccent,
                canBeOrchestrator: Bool, isEnabled: Bool, isFreeBuiltin: Bool? = nil, userDisabled: Bool? = nil) {
        self.id = id
        self.name = name
        self.handle = handle
        self.roleSummary = roleSummary
        self.driver = driver
        self.binaryPath = binaryPath
        self.modelId = modelId
        self.reasoningEffort = reasoningEffort
        self.apiBaseURL = apiBaseURL
        self.apiKey = apiKey
        self.customCommandTemplate = customCommandTemplate
        self.accent = accent
        self.canBeOrchestrator = canBeOrchestrator
        self.isEnabled = isEnabled
        self.isFreeBuiltin = isFreeBuiltin
        self.userDisabled = userDisabled
    }

    /// The OpenCode provider lists both standard and limited-time free models.
    /// An old "free-" agent ID, a display name or an unset model does not establish pricing.
    public static func isOpenCodeFreeModel(_ identifier: String) -> Bool {
        guard identifier.hasPrefix("opencode/") else { return false }
        if identifier == "opencode/big-pickle" { return true }
        guard identifier.hasSuffix("-free") else { return false }
        let name = identifier.dropFirst("opencode/".count).dropLast(5)
        return name.utf8.contains(where: asciiAlphanumeric) &&
            name.utf8.allSatisfy { asciiAlphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 }
    }

    private static func asciiAlphanumeric(_ c: UInt8) -> Bool {
        (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
    }

    public var isFreePoolAgent: Bool {
        driver == .opencodeCLI && Self.isOpenCodeFreeModel(modelId)
    }

    public var needsOpenCodeReview: Bool {
        isFreeBuiltin == true && driver == .opencodeCLI && !isFreePoolAgent
    }

    static let catalogRole = "OpenCode 同步成员 · 免费期与限额以服务方为准"

    var generatedFreeLabel: Bool {
        guard name.hasSuffix(" Free") else { return false }
        if Self.builtInFreeRoster().contains(where: { $0.id == id && $0.name == name }) { return true }
        let slug = (modelId.split(separator: "/", maxSplits: 1).last.map(String.init) ?? "")
            .replacingOccurrences(of: "-free", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
        return name == Self.freeDisplayName(slug)
    }

    static func freeDisplayName(_ slug: String) -> String {
        slug.split(separator: "-").map { token -> String in
            let s = String(token)
            return s.count <= 3 ? s.uppercased() : s.prefix(1).uppercased() + s.dropFirst()
        }.joined(separator: " ") + " Free"
    }

    /// Correct generated labels only. Preserve user edits, history, IDs and membership.
    mutating func reconcileLegacyFreeMember() {
        guard isFreeBuiltin == true else { return }
        if roleSummary == "OpenCode 实时同步免费模型 · 零费用" {
            if !isFreePoolAgent && generatedFreeLabel { name.removeLast(5) }
            roleSummary = isFreePoolAgent ? Self.catalogRole : "请核对模型及计费方式"
        }
        if driver != .opencodeCLI { isFreeBuiltin = nil }
        if needsOpenCodeReview { isEnabled = false }
    }

    public static func defaultRoster() -> [AgentConfig] {
        [
            AgentConfig(
                id: "neon",
                name: "Neon",
                handle: "neon",
                roleSummary: "综合统筹 · 方案审美 · 联网调研 · 长上下文",
                driver: .agyCLI,
                binaryPath: "",
                modelId: "gemini-4-neon-high",
                apiBaseURL: "",
                apiKey: "",
                customCommandTemplate: "",
                accent: .cyan,
                canBeOrchestrator: true,
                isEnabled: true
            ),
            AgentConfig(
                id: "gpt",
                name: "GPT 6.2",
                handle: "gpt",
                roleSummary: "严谨逻辑 · 深度审计 · 排错监工 · 工程实现",
                driver: .codexCLI,
                binaryPath: "",
                modelId: "",
                apiBaseURL: "",
                apiKey: "",
                customCommandTemplate: "",
                accent: .emerald,
                canBeOrchestrator: true,
                isEnabled: true
            ),
            AgentConfig(
                id: "deepseek",
                name: "DeepSeek",
                handle: "deepseek",
                roleSummary: "极速高性价比 · 初稿起草 · 批量整理",
                driver: .opencodeCLI,
                binaryPath: "",
                modelId: "",
                apiBaseURL: "",
                apiKey: "",
                customCommandTemplate: "",
                accent: .indigo,
                canBeOrchestrator: false,
                isEnabled: true
            )
        ] + builtInFreeRoster()
    }

    /// Initial suggestions. The local catalog and user opt-outs determine availability.
    public static func builtInFreeRoster() -> [AgentConfig] {
        let specs: [(id: String, name: String, handle: String, modelId: String, role: String, accent: AgentAccent)] = [
            ("free-ds-41", "DeepSeek 4.1 Free", "dsfree", "opencode/deepseek-v4.1-flash-free", "免费极速 · 综合问答与初稿", .indigo),
            ("free-mimo-26", "MiMo 2.6 Free", "mimo", "opencode/mimo-v2.6-flash-free", "免费极速 · 轻量推理与文案", .cyan),
            ("free-nemotron-fast", "Nemotron 3.5 Fast", "nemotron", "opencode/nemotron-3.5-lightning-free", "免费高速 · 长文本整理与提取", .emerald),
            ("free-nemotron-vl", "Nemotron 3.5 VL", "nemotronvl", "opencode/nemotron-3.5-super-vl-free", "免费多模态 · 视觉与图文理解", .emerald),
            ("free-flint-40b", "Flint 40B Free", "flint", "opencode/flint-40b-free", "免费通用 · 中等规模均衡对话", .amber),
            ("free-hy4-flash", "HY4 Flash Free", "hy4", "opencode/hy4-flash-free", "免费极速 · 中文润色与改写", .cyan),
            ("free-big-pickle", "Big Pickle Free", "bigpickle", "opencode/big-pickle", "免费实验 · 创意发散与头脑风暴", .purple),
            ("free-iceman", "Iceman Free", "iceman", "opencode/iceman-free", "免费实验 · 冷静结构化分析", .cyan),
            ("free-seaglass", "Seaglass Alpha", "seaglass", "opencode/seaglass-alpha-free", "免费预览 · 轻快问答与摘要", .indigo),
            ("free-savant", "SubQ Savant 1.4", "savant", "opencode/subq-savant-1.4-free", "免费拆解 · 子问题分步推理", .purple),
            ("free-tidepool", "Tidepool Alpha", "tidepool", "opencode/tidepool-alpha-free", "免费预览 · 通用协作与补充", .amber),
            ("free-tinsel", "Tinsel Alpha", "tinsel", "opencode/tinsel-alpha-free", "免费预览 · 轻量表达与润色", .rose)
        ]

        return specs.map { spec in
            AgentConfig(
                id: spec.id,
                name: spec.name,
                handle: spec.handle,
                roleSummary: spec.role,
                driver: .opencodeCLI,
                binaryPath: "",
                modelId: spec.modelId,
                reasoningEffort: nil,
                apiBaseURL: "",
                apiKey: "",
                customCommandTemplate: "",
                accent: spec.accent,
                canBeOrchestrator: false,
                isEnabled: true,
                isFreeBuiltin: true
            )
        }
    }
}

// MARK: - Runtime Agent Status & Implicit Active Review

public enum AgentRuntimeState: Equatable, Sendable {
    case idle
    case thinking(startedAt: Date, latestActivity: String)
    case rateLimited(retryAt: Date?, detail: String)
    case error(String)

    public var isBusy: Bool {
        if case .thinking = self { return true }
        return false
    }
}

public enum ReviewKind: String, Codable, Equatable, Sendable {
    case explicitReview   // Explicit peer review / audit request in chat (e.g. "@gpt 审查 @neon")
    case watchdogCheckup  // Periodic Watchdog health inspection
}

/// Implicit Dynamic Island review state — non-nil ONLY while a supervisor is actively reviewing or auditing.
public struct ActiveReviewState: Identifiable, Equatable, Sendable {
    public var id: UUID = UUID()
    public var roomId: UUID
    public var kind: ReviewKind
    public var supervisorAgentId: String
    public var supervisorName: String
    public var targetAgentId: String?
    public var targetName: String
    public var accent: AgentAccent
    public var stageLabel: String
    public var startedAt: Date = Date()

    public var headline: String {
        switch kind {
        case .explicitReview:
            return "\(supervisorName) 正在审查 \(targetName)"
        case .watchdogCheckup:
            return "\(supervisorName) 正在巡检 \(targetName)"
        }
    }
}

// MARK: - Chat Messages & Artifacts

public enum MessageSenderType: String, Codable, Sendable {
    case user
    case agent
    case system
    case watchdog

    var isConversationContent: Bool { self == .user || self == .agent }
}

public struct ToolActivity: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID = UUID()
    public var label: String
    public var timestamp: Date = Date()
    /// Optional so older histories remain decodable without a database migration.
    public var isProgressSummary: Bool? = nil
}

public struct FileCardItem: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID = UUID()
    public var fileName: String
    public var relativePath: String
    public var sizeBytes: Int64
}

struct RelayDirective: Codable, Equatable {
    var targetHandle: String
    var instruction: String
}

public struct TokenUsageSnapshot: Codable, Equatable, Sendable {
    /// Total prompt input tokens (normalized to ALWAYS include `cacheReadTokens`).
    public var inputTokens: Int = 0
    /// Completion output tokens.
    public var outputTokens: Int = 0
    /// Reasoning / thinking tokens (subset or extra reported by CLI).
    public var thinkingTokens: Int = 0
    /// Prompt tokens served from provider prefix cache.
    public var cacheReadTokens: Int = 0
    /// Prompt tokens written into cache (when reported separately, e.g. OpenCode/Anthropic).
    public var cacheWriteTokens: Int = 0
    /// Total billed/counted tokens.
    public var totalTokens: Int = 0
    /// Optional provider-reported USD cost.
    public var costUSD: Double? = nil

    public var uncachedInputTokens: Int {
        max(0, inputTokens - cacheReadTokens)
    }

    /// Fraction in 0...1 representing prompt cache hit ratio (`cacheRead / input`).
    public var cacheHitRate: Double {
        guard inputTokens > 0 else { return 0 }
        return min(1.0, max(0.0, Double(cacheReadTokens) / Double(inputTokens)))
    }

    public var effectiveTotalTokens: Int {
        if totalTokens > 0 { return totalTokens }
        return inputTokens + outputTokens
    }

    public var hasData: Bool {
        effectiveTotalTokens > 0 || inputTokens > 0 || outputTokens > 0 || cacheReadTokens > 0
    }
}

public enum UsagePurpose: String, Codable, Sendable {
    case conversation, title, compression, watchdog, watchdogRestart
}

public struct UsageLedgerEntry: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID = UUID()
    public var timestamp: Date = Date()
    public var roomId: UUID
    public var roomTitle: String
    public var agentId: String
    public var agentName: String
    public var driver: DriverType
    public var modelId: String
    public var usage: TokenUsageSnapshot
    public var durationSeconds: Double
    public var isFreePool: Bool = false
    public var purpose: UsagePurpose? = nil
    public var usageReported: Bool? = nil
}

public struct ChatMessage: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID = UUID()
    public var senderType: MessageSenderType
    public var agentId: String?
    public var senderName: String
    public var content: String
    public var thinkingContent: String? = nil
    public var activities: [ToolActivity] = []
    public var fileCards: [FileCardItem] = []
    public var relayTarget: String?
    public var isStreaming: Bool = false
    public var isError: Bool = false
    public var timestamp: Date = Date()
    public var durationSeconds: Double?
    public var resolvedModel: String? = nil
    public var resolvedReasoningEffort: String? = nil
    public var usage: TokenUsageSnapshot? = nil
    public var sourceUserMessageID: UUID? = nil
    // Absent in legacy histories. Only set between submission and first driver handoff.
    public var awaitingDispatch: Bool? = nil
    var deliveries: [DeliveryReceipt]? = nil
    public internal(set) var wasStopped: Bool? = nil
    var workspaceChanges: [ReviewFileChange]? = nil
    var reviewReceipt: ReviewReceipt? = nil
    public internal(set) var decision: ReplyDecision? = nil
    public internal(set) var decisionReplyTo: UUID? = nil
    // Only the questions already presented when this request joined the queue
    // may be closed by its eventual success. Nil retains the normal turn boundary.
    var supersededWhenQueued: [UUID]? = nil

    // Undelivered user requests stay visible in the transcript but are not model context.
    var canIncludeInContext: Bool {
        guard senderType.isConversationContent, !isStreaming, !isError,
              wasStopped != true, awaitingDispatch != true else { return false }
        return senderType != .user || deliveries == nil || hasSuccessfulDelivery
    }
}

// MARK: - Watchdog Configuration & State

public struct WatchdogConfig: Codable, Equatable, Sendable {
    public var isEnabled: Bool = false
    public var targetAgentId: String
    public var supervisorAgentId: String
    public var intervalMinutes: Int = 60
    public var maxRestarts: Int = 3
    public var restartsUsed: Int = 0
    public var originalGoal: String = ""
    public var lastCheckAt: Date?
    public var nextCheckAt: Date?
    public var lastVerdict: String?
    public var localFirst: Bool? = nil
}

public struct PendingWatchdogProposal: Identifiable, Equatable, Sendable {
    public var id: UUID = UUID()
    public let roomId: UUID
    public var targetAgentId: String
    public var targetName: String
    public var supervisorAgentId: String
    public var supervisorName: String
    public var intervalMinutes: Int
    public var maxRestarts: Int = 3
    public var goal: String
}

public struct RoomContextMetrics: Equatable, Sendable {
    public var estimatedTokens: Int
    public var activeMessageCount: Int

    /// Implicit display threshold: stays 100% hidden on short chats; surfaces subtly once context gets heavy.
    public var shouldSurfaceHint: Bool {
        estimatedTokens >= 12_000 || activeMessageCount >= 16
    }

    public var formattedTokens: String {
        if estimatedTokens < 1000 {
            return "\(estimatedTokens)"
        }
        return String(format: "%.1fK", Double(estimatedTokens) / 1000.0)
    }
}

// MARK: - Task Plan / Floating Todo List (Implicit Multi-Step Progress Board)

public enum TodoItemStatus: String, Codable, Equatable, Sendable {
    case pending
    case inProgress
    case done
}

public struct TaskTodoItem: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID = UUID()
    public var title: String
    public var status: TodoItemStatus = .pending
    public var assigneeHandle: String? = nil

    public static func merging(_ incoming: [Self], into existing: [Self], replacingPlan: Bool) -> [Self] {
        var plan = replacingPlan ? [] : existing
        var matched = Set<UUID>()
        for var step in incoming {
            let candidates = existing.filter {
                $0.title == step.title &&
                    (step.assigneeHandle == nil || $0.assigneeHandle?.lowercased() == step.assigneeHandle?.lowercased())
            }
            if candidates.count == 1, let previous = candidates.first, matched.insert(previous.id).inserted {
                step.id = previous.id
                step.assigneeHandle = step.assigneeHandle ?? previous.assigneeHandle
            } else if !replacingPlan && !candidates.isEmpty {
                continue
            }
            if let position = plan.firstIndex(where: { $0.id == step.id }) {
                plan[position] = step
            } else {
                plan.append(step)
            }
        }
        return plan
    }
}

// MARK: - Task Room (1 Room = 1 Isolated Shared Subdirectory)

struct CheckpointChatTurn: Codable, Equatable {
    let replyID: UUID
    let userMessageID: UUID?
    let todosBefore: [TaskTodoItem]?
    let todosAfter: [TaskTodoItem]?
}

public struct AgentSessionBinding: Codable, Equatable, Sendable {
    public static let currentProtocolVersion = 2

    public let sessionId: String
    public let driver: DriverType
    public let modelId: String
    public let canonicalWorkingDirectory: String
    public let promptProtocolVersion: Int
    public let createdAt: Date

    public init(
        sessionId: String, driver: DriverType, modelId: String, canonicalWorkingDirectory: String,
        promptProtocolVersion: Int = AgentSessionBinding.currentProtocolVersion, createdAt: Date = Date()
    ) {
        self.sessionId = sessionId
        self.driver = driver
        self.modelId = modelId
        self.canonicalWorkingDirectory = canonicalWorkingDirectory
        self.promptProtocolVersion = promptProtocolVersion
        self.createdAt = createdAt
    }
}

public struct TaskRoom: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID = UUID()
    public var title: String
    public var folderName: String
    public var createdAt: Date = Date()
    public var updatedAt: Date = Date()
    public var messages: [ChatMessage] = []
    /// Only explicitly selected source rooms may contribute automatic excerpts to this room.
    public internal(set) var recallSourceIDs: [UUID]? = nil
    // Kept for older app versions. Only a validated binding can authorize a resume.
    public var agentSessions: [String: String] = [:]
    public internal(set) var sessionBindings: [String: AgentSessionBinding]? = nil
    public var watchdog: WatchdogConfig?
    public var snapshotCount: Int = 0
    public var compressedUpToCount: Int? = nil
    public var verifiedCompressionThrough: Int? = nil
    public var verifiedCompressionBrief: String? = nil
    var compressionResume: CompressionResume? = nil
    public var memberIds: [String]? = nil // Per-room group roster (nil = all enabled agents for backwards compatibility)
    public var orchestratorId: String? = nil
    public var hasAutoTitled: Bool? = nil // Keeps existing titles stable across upgrades and local title generation
    public var todos: [TaskTodoItem]? = nil // Implicit multi-step task checklist (nil/empty = completely hidden)
    var checkpointTurns: [UUID: CheckpointChatTurn]? = nil
    var lastAppliedUndo: String? = nil

    mutating func setSessionBinding(_ binding: AgentSessionBinding, for agentID: String) {
        agentSessions[agentID] = binding.sessionId
        if sessionBindings == nil { sessionBindings = [:] }
        sessionBindings?[agentID] = binding
    }

    mutating func clearSession(for agentID: String) {
        agentSessions.removeValue(forKey: agentID)
        sessionBindings?.removeValue(forKey: agentID)
        if sessionBindings?.isEmpty == true { sessionBindings = nil }
    }

    mutating func clearAllSessions() {
        agentSessions.removeAll()
        sessionBindings = nil
    }
}

// MARK: - Persisted App Config

struct PersistedAppState: Codable {
    var agents: [AgentConfig]
    var activeOrchestratorId: String
    var maxAutoHops: Int
    var rooms: [TaskRoom]
    var selectedRoomId: UUID?
    var defaultCrewIds: [String]? = nil
    var permissionMode: ExecutionPermissionMode? = nil
}

// MARK: - CLI Error Classification

enum RunnerErrorKind: Equatable {
    case none
    case rateLimited
    case authExpired
    case network
    case cancelled
    case generic
}

struct RunnerResult {
    var finalText: String
    var sessionId: String?
    var activities: [ToolActivity]
    var errorKind: RunnerErrorKind
    var errorMessage: String?
    var durationSeconds: Double
    var resolvedModel: String? = nil
    var resolvedReasoningEffort: String? = nil
    var usage: TokenUsageSnapshot? = nil
    var receivedThinkingSignal: Bool = false
    var blockedBeforeLaunch: Bool = false
}

// MARK: - Resilient Forward/Backward-Compatible Decoders (Never Fail Old Databases on Schema Evolution)

extension AgentConfig {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        handle = try c.decodeIfPresent(String.self, forKey: .handle) ?? id
        roleSummary = try c.decodeIfPresent(String.self, forKey: .roleSummary) ?? ""
        driver = try c.decodeIfPresent(DriverType.self, forKey: .driver) ?? .customCLI
        binaryPath = try c.decodeIfPresent(String.self, forKey: .binaryPath) ?? ""
        modelId = try c.decodeIfPresent(String.self, forKey: .modelId) ?? ""
        reasoningEffort = try c.decodeIfPresent(String.self, forKey: .reasoningEffort)
        apiBaseURL = try c.decodeIfPresent(String.self, forKey: .apiBaseURL) ?? ""
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        customJSONEvents = try c.decodeIfPresent(Bool.self, forKey: .customJSONEvents)
        customCommandTemplate = try c.decodeIfPresent(String.self, forKey: .customCommandTemplate) ?? ""
        accent = try c.decodeIfPresent(AgentAccent.self, forKey: .accent) ?? .cyan
        canBeOrchestrator = try c.decodeIfPresent(Bool.self, forKey: .canBeOrchestrator) ?? false
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        isFreeBuiltin = try c.decodeIfPresent(Bool.self, forKey: .isFreeBuiltin)
        userDisabled = try c.decodeIfPresent(Bool.self, forKey: .userDisabled)
    }
}

extension TokenUsageSnapshot {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inputTokens = try c.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0
        outputTokens = try c.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0
        thinkingTokens = try c.decodeIfPresent(Int.self, forKey: .thinkingTokens) ?? 0
        cacheReadTokens = try c.decodeIfPresent(Int.self, forKey: .cacheReadTokens) ?? 0
        cacheWriteTokens = try c.decodeIfPresent(Int.self, forKey: .cacheWriteTokens) ?? 0
        totalTokens = try c.decodeIfPresent(Int.self, forKey: .totalTokens) ?? 0
        costUSD = try c.decodeIfPresent(Double.self, forKey: .costUSD)
    }
}

extension UsageLedgerEntry {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        timestamp = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        roomId = try c.decodeIfPresent(UUID.self, forKey: .roomId) ?? UUID()
        roomTitle = try c.decodeIfPresent(String.self, forKey: .roomTitle) ?? "未命名任务"
        agentId = try c.decodeIfPresent(String.self, forKey: .agentId) ?? ""
        agentName = try c.decodeIfPresent(String.self, forKey: .agentName) ?? ""
        driver = try c.decodeIfPresent(DriverType.self, forKey: .driver) ?? .customCLI
        modelId = try c.decodeIfPresent(String.self, forKey: .modelId) ?? ""
        usage = try c.decodeIfPresent(TokenUsageSnapshot.self, forKey: .usage) ?? TokenUsageSnapshot()
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? 0
        isFreePool = try c.decodeIfPresent(Bool.self, forKey: .isFreePool) ?? false
        purpose = try c.decodeIfPresent(UsagePurpose.self, forKey: .purpose)
        usageReported = try c.decodeIfPresent(Bool.self, forKey: .usageReported)
    }
}

extension ChatMessage {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        senderType = try c.decodeIfPresent(MessageSenderType.self, forKey: .senderType) ?? .system
        agentId = try c.decodeIfPresent(String.self, forKey: .agentId)
        senderName = try c.decodeIfPresent(String.self, forKey: .senderName) ?? ""
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        thinkingContent = try c.decodeIfPresent(String.self, forKey: .thinkingContent)
        activities = try c.decodeIfPresent([ToolActivity].self, forKey: .activities) ?? []
        fileCards = try c.decodeIfPresent([FileCardItem].self, forKey: .fileCards) ?? []
        relayTarget = try c.decodeIfPresent(String.self, forKey: .relayTarget)
        isStreaming = try c.decodeIfPresent(Bool.self, forKey: .isStreaming) ?? false
        isError = try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false
        timestamp = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        resolvedModel = try c.decodeIfPresent(String.self, forKey: .resolvedModel)
        resolvedReasoningEffort = try c.decodeIfPresent(String.self, forKey: .resolvedReasoningEffort)
        usage = try c.decodeIfPresent(TokenUsageSnapshot.self, forKey: .usage)
        sourceUserMessageID = try c.decodeIfPresent(UUID.self, forKey: .sourceUserMessageID)
        awaitingDispatch = try c.decodeIfPresent(Bool.self, forKey: .awaitingDispatch)
        deliveries = try c.decodeIfPresent([DeliveryReceipt].self, forKey: .deliveries)
        wasStopped = try c.decodeIfPresent(Bool.self, forKey: .wasStopped)
        workspaceChanges = try c.decodeIfPresent([ReviewFileChange].self, forKey: .workspaceChanges)
        reviewReceipt = try c.decodeIfPresent(ReviewReceipt.self, forKey: .reviewReceipt)
        decision = try c.decodeIfPresent(ReplyDecision.self, forKey: .decision)
        decisionReplyTo = try c.decodeIfPresent(UUID.self, forKey: .decisionReplyTo)
        supersededWhenQueued = try c.decodeIfPresent([UUID].self, forKey: .supersededWhenQueued)
    }
}

extension WatchdogConfig {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        targetAgentId = try c.decodeIfPresent(String.self, forKey: .targetAgentId) ?? ""
        supervisorAgentId = try c.decodeIfPresent(String.self, forKey: .supervisorAgentId) ?? ""
        intervalMinutes = try c.decodeIfPresent(Int.self, forKey: .intervalMinutes) ?? 60
        maxRestarts = try c.decodeIfPresent(Int.self, forKey: .maxRestarts) ?? 3
        restartsUsed = try c.decodeIfPresent(Int.self, forKey: .restartsUsed) ?? 0
        originalGoal = try c.decodeIfPresent(String.self, forKey: .originalGoal) ?? ""
        lastCheckAt = try c.decodeIfPresent(Date.self, forKey: .lastCheckAt)
        nextCheckAt = try c.decodeIfPresent(Date.self, forKey: .nextCheckAt)
        lastVerdict = try c.decodeIfPresent(String.self, forKey: .lastVerdict)
        localFirst = try c.decodeIfPresent(Bool.self, forKey: .localFirst)
    }
}

extension TaskRoom {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "新任务"
        folderName = try c.decodeIfPresent(String.self, forKey: .folderName) ?? id.uuidString
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        messages = try c.decodeIfPresent([ChatMessage].self, forKey: .messages) ?? []
        recallSourceIDs = try c.decodeIfPresent([UUID].self, forKey: .recallSourceIDs)
        agentSessions = try c.decodeIfPresent([String: String].self, forKey: .agentSessions) ?? [:]
        // Damaged or newer optional session metadata must not prevent a room and its chat from loading.
        sessionBindings = try? c.decodeIfPresent([String: AgentSessionBinding].self, forKey: .sessionBindings)
        watchdog = try c.decodeIfPresent(WatchdogConfig.self, forKey: .watchdog)
        snapshotCount = try c.decodeIfPresent(Int.self, forKey: .snapshotCount) ?? 0
        compressedUpToCount = try c.decodeIfPresent(Int.self, forKey: .compressedUpToCount)
        verifiedCompressionThrough = try c.decodeIfPresent(Int.self, forKey: .verifiedCompressionThrough)
        verifiedCompressionBrief = try c.decodeIfPresent(String.self, forKey: .verifiedCompressionBrief)
        compressionResume = try c.decodeIfPresent(CompressionResume.self, forKey: .compressionResume)
        memberIds = try c.decodeIfPresent([String].self, forKey: .memberIds)
        orchestratorId = try c.decodeIfPresent(String.self, forKey: .orchestratorId)
        hasAutoTitled = try c.decodeIfPresent(Bool.self, forKey: .hasAutoTitled)
        todos = try c.decodeIfPresent([TaskTodoItem].self, forKey: .todos)
        checkpointTurns = try c.decodeIfPresent([UUID: CheckpointChatTurn].self, forKey: .checkpointTurns)
        lastAppliedUndo = try c.decodeIfPresent(String.self, forKey: .lastAppliedUndo)
    }
}

extension PersistedAppState {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agents = try c.decodeIfPresent([AgentConfig].self, forKey: .agents) ?? AgentConfig.defaultRoster()
        activeOrchestratorId = try c.decodeIfPresent(String.self, forKey: .activeOrchestratorId) ?? "neon"
        maxAutoHops = try c.decodeIfPresent(Int.self, forKey: .maxAutoHops) ?? 3
        rooms = try c.decodeIfPresent([TaskRoom].self, forKey: .rooms) ?? []
        selectedRoomId = try c.decodeIfPresent(UUID.self, forKey: .selectedRoomId)
        defaultCrewIds = try c.decodeIfPresent([String].self, forKey: .defaultCrewIds)
        permissionMode = try c.decodeIfPresent(ExecutionPermissionMode.self, forKey: .permissionMode)
    }
}
