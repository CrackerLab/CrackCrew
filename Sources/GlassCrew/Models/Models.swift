import Foundation
import SwiftUI

// MARK: - Execution Permission & Sandbox Tier

enum ExecutionPermissionMode: String, Codable, CaseIterable, Identifiable {
    case safe   // Read-only plan mode + OS sandbox (Default)
    case auto   // Workspace-write OS sandbox + auto-approve inside task dir (Recommended default)
    case turbo  // Unsandboxed full access (Explicit user opt-in)

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .safe: return "安全"
        case .auto: return "自动"
        case .turbo: return "全权"
        }
    }

    var badgeSubtitle: String {
        switch self {
        case .safe: return "Default · 只读沙盒"
        case .auto: return "Auto · 任务目录沙盒"
        case .turbo: return "Turbo · 无沙盒全权"
        }
    }

    var description: String {
        switch self {
        case .safe: return "只读分析、出方案与审稿，不修改文件、不执行破坏性命令。"
        case .auto: return "锁死在当前任务子目录沙盒内自动放行读写，适合日常协作与夜间挂机。"
        case .turbo: return "放开目录沙盒与终端限制，可跨目录操作和装包，仅在信任工程任务时开启。"
        }
    }

    var iconName: String {
        switch self {
        case .safe: return "lock.shield"
        case .auto: return "checkmark.shield"
        case .turbo: return "bolt.shield"
        }
    }
}

// MARK: - Driver & Agent Configuration

enum DriverType: String, Codable, CaseIterable, Identifiable {
    case agyCLI = "agy_cli"
    case codexCLI = "codex_cli"
    case opencodeCLI = "opencode_cli"
    case customCLI = "custom_cli"
    case openAIAPI = "openai_api"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .agyCLI: return "Antigravity CLI (agy)"
        case .codexCLI: return "Codex CLI (codex)"
        case .opencodeCLI: return "OpenCode CLI (opencode)"
        case .customCLI: return "自定义本机 CLI"
        case .openAIAPI: return "OpenAI 兼容 API 直连"
        }
    }

    var shortBadge: String {
        switch self {
        case .agyCLI: return "agy"
        case .codexCLI: return "codex"
        case .opencodeCLI: return "opencode"
        case .customCLI: return "CLI"
        case .openAIAPI: return "API"
        }
    }

    var isMonitoredByQuotaView: Bool {
        switch self {
        case .agyCLI, .codexCLI, .opencodeCLI: return true
        case .customCLI, .openAIAPI: return false
        }
    }
}

/// Authentic macOS Dark Mode Apple HIG system accents (preserving legacy raw values for state.json compatibility).
enum AgentAccent: String, Codable, CaseIterable, Identifiable {
    case cyan
    case emerald
    case indigo
    case amber
    case rose
    case purple

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .cyan:    return Color(red: 0.039, green: 0.518, blue: 1.000) // Apple System Blue (#0A84FF)
        case .emerald: return Color(red: 0.188, green: 0.820, blue: 0.345) // Apple System Green (#30D158)
        case .indigo:  return Color(red: 0.459, green: 0.451, blue: 1.000) // Vibrant macOS Dark Mode Indigo (#7573FF)
        case .amber:   return Color(red: 1.000, green: 0.624, blue: 0.039) // Apple System Orange (#FF9F0A)
        case .rose:    return Color(red: 1.000, green: 0.271, blue: 0.227) // Apple System Red (#FF453A)
        case .purple:  return Color(red: 0.749, green: 0.353, blue: 0.949) // Apple System Purple (#BF5AF2)
        }
    }

    var displayName: String {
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

struct AgentConfig: Identifiable, Codable, Equatable {
    var id: String
    var name: String              // Display name, e.g. "Neon", "GPT 6.2", "DeepSeek"
    var handle: String            // @handle without @, e.g. "neon", "gpt", "deepseek"
    var roleSummary: String       // Short capability label for orchestrator routing
    var driver: DriverType
    var binaryPath: String        // Optional override; empty = auto-resolve
    var modelId: String           // e.g. "gemini-4-neon-high", "", "deepseek/deepseek-chat"
    var reasoningEffort: String? = nil // Optional override: "low", "medium", "high", "xhigh", "max", "ultra"
    var apiBaseURL: String        // Only for openAIAPI
    var apiKey: String            // Only for openAIAPI
    var customCommandTemplate: String // Only for customCLI, supports {{prompt}}
    var accent: AgentAccent
    var canBeOrchestrator: Bool
    var isEnabled: Bool
    var isFreeBuiltin: Bool? = nil

    /// Identifies built-in zero-cost OpenCode free-tier members so UI selectors can fold them neatly by default.
    var isFreePoolAgent: Bool {
        if isFreeBuiltin == true { return true }
        if id.hasPrefix("free-") { return true }
        return driver == .opencodeCLI && modelId.lowercased().hasPrefix("opencode/")
    }

    static func defaultRoster() -> [AgentConfig] {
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

    /// All 12 verified zero-cost built-in OpenCode Zen free models (zero extra login or API key needed).
    static func builtInFreeRoster() -> [AgentConfig] {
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

enum AgentRuntimeState: Equatable {
    case idle
    case thinking(startedAt: Date, latestActivity: String)
    case rateLimited(retryAt: Date?, detail: String)
    case error(String)

    var isBusy: Bool {
        if case .thinking = self { return true }
        return false
    }
}

enum ReviewKind: String, Codable, Equatable {
    case explicitReview   // Explicit peer review / audit request in chat (e.g. "@gpt 审查 @neon")
    case watchdogCheckup  // Periodic Watchdog health inspection
}

/// Implicit Dynamic Island review state — non-nil ONLY while a supervisor is actively reviewing or auditing.
struct ActiveReviewState: Identifiable, Equatable {
    var id: UUID = UUID()
    var roomId: UUID
    var kind: ReviewKind
    var supervisorAgentId: String
    var supervisorName: String
    var targetAgentId: String?
    var targetName: String
    var accent: AgentAccent
    var stageLabel: String
    var startedAt: Date = Date()

    var headline: String {
        switch kind {
        case .explicitReview:
            return "\(supervisorName) 正在审查 \(targetName)"
        case .watchdogCheckup:
            return "\(supervisorName) 正在巡检 \(targetName)"
        }
    }
}

// MARK: - Chat Messages & Artifacts

enum MessageSenderType: String, Codable {
    case user
    case agent
    case system
    case watchdog
}

struct ToolActivity: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var label: String
    var timestamp: Date = Date()
}

struct FileCardItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var fileName: String
    var relativePath: String
    var sizeBytes: Int64
}

struct RelayDirective: Codable, Equatable {
    var targetHandle: String
    var instruction: String
}

struct TokenUsageSnapshot: Codable, Equatable {
    /// Total prompt input tokens (normalized to ALWAYS include `cacheReadTokens`).
    var inputTokens: Int = 0
    /// Completion output tokens.
    var outputTokens: Int = 0
    /// Reasoning / thinking tokens (subset or extra reported by CLI).
    var thinkingTokens: Int = 0
    /// Prompt tokens served from provider prefix cache.
    var cacheReadTokens: Int = 0
    /// Prompt tokens written into cache (when reported separately, e.g. OpenCode/Anthropic).
    var cacheWriteTokens: Int = 0
    /// Total billed/counted tokens.
    var totalTokens: Int = 0
    /// Optional provider-reported USD cost.
    var costUSD: Double? = nil

    var uncachedInputTokens: Int {
        max(0, inputTokens - cacheReadTokens)
    }

    /// Fraction in 0...1 representing prompt cache hit ratio (`cacheRead / input`).
    var cacheHitRate: Double {
        guard inputTokens > 0 else { return 0 }
        return min(1.0, max(0.0, Double(cacheReadTokens) / Double(inputTokens)))
    }

    var effectiveTotalTokens: Int {
        if totalTokens > 0 { return totalTokens }
        return inputTokens + outputTokens
    }

    var hasData: Bool {
        effectiveTotalTokens > 0 || inputTokens > 0 || outputTokens > 0 || cacheReadTokens > 0
    }
}

enum UsagePurpose: String, Codable {
    case conversation, title, compression, watchdog, watchdogRestart
}

struct UsageLedgerEntry: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var roomId: UUID
    var roomTitle: String
    var agentId: String
    var agentName: String
    var driver: DriverType
    var modelId: String
    var usage: TokenUsageSnapshot
    var durationSeconds: Double
    var isFreePool: Bool = false
    var purpose: UsagePurpose? = nil
    var usageReported: Bool? = nil
}

struct ChatMessage: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var senderType: MessageSenderType
    var agentId: String?
    var senderName: String
    var content: String
    var thinkingContent: String? = nil
    var activities: [ToolActivity] = []
    var fileCards: [FileCardItem] = []
    var relayTarget: String?
    var isStreaming: Bool = false
    var isError: Bool = false
    var timestamp: Date = Date()
    var durationSeconds: Double?
    var resolvedModel: String? = nil
    var resolvedReasoningEffort: String? = nil
    var usage: TokenUsageSnapshot? = nil
    var sourceUserMessageID: UUID? = nil
    var workspaceChanges: [ReviewFileChange]? = nil
    var reviewReceipt: ReviewReceipt? = nil
}

// MARK: - Watchdog Configuration & State

struct WatchdogConfig: Codable, Equatable {
    var isEnabled: Bool = false
    var targetAgentId: String
    var supervisorAgentId: String
    var intervalMinutes: Int = 60
    var maxRestarts: Int = 3
    var restartsUsed: Int = 0
    var originalGoal: String = ""
    var lastCheckAt: Date?
    var nextCheckAt: Date?
    var lastVerdict: String?
    var localFirst: Bool? = nil
}

struct PendingWatchdogProposal: Identifiable, Equatable {
    var id: UUID = UUID()
    let roomId: UUID
    var targetAgentId: String
    var targetName: String
    var supervisorAgentId: String
    var supervisorName: String
    var intervalMinutes: Int
    var maxRestarts: Int = 3
    var goal: String
}

struct RoomContextMetrics: Equatable {
    var estimatedTokens: Int
    var activeMessageCount: Int

    /// Implicit display threshold: stays 100% hidden on short chats; surfaces subtly once context gets heavy.
    var shouldSurfaceHint: Bool {
        estimatedTokens >= 12_000 || activeMessageCount >= 16
    }

    var formattedTokens: String {
        if estimatedTokens < 1000 {
            return "\(estimatedTokens)"
        }
        return String(format: "%.1fK", Double(estimatedTokens) / 1000.0)
    }
}

// MARK: - Task Plan / Floating Todo List (Implicit Multi-Step Progress Board)

enum TodoItemStatus: String, Codable, Equatable {
    case pending
    case inProgress
    case done
}

struct TaskTodoItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var status: TodoItemStatus = .pending
    var assigneeHandle: String? = nil

    static func merging(_ incoming: [Self], into existing: [Self], replacingPlan: Bool) -> [Self] {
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

struct TaskRoom: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var folderName: String
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var messages: [ChatMessage] = []
    var agentSessions: [String: String] = [:] // agentId -> CLI session/conversation ID
    var watchdog: WatchdogConfig?
    var snapshotCount: Int = 0
    var compressedUpToCount: Int? = nil
    var verifiedCompressionThrough: Int? = nil
    var verifiedCompressionBrief: String? = nil
    var memberIds: [String]? = nil // Per-room group roster (nil = all enabled agents for backwards compatibility)
    var hasAutoTitled: Bool? = nil // True once background auto-title summarization has run
    var todos: [TaskTodoItem]? = nil // Implicit multi-step task checklist (nil/empty = completely hidden)
    var checkpointTurns: [UUID: CheckpointChatTurn]? = nil
    var lastAppliedUndo: String? = nil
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
    var thinkingText: String = ""
}

// MARK: - Resilient Forward/Backward-Compatible Decoders (Never Fail Old Databases on Schema Evolution)

extension AgentConfig {
    init(from decoder: Decoder) throws {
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
        customCommandTemplate = try c.decodeIfPresent(String.self, forKey: .customCommandTemplate) ?? ""
        accent = try c.decodeIfPresent(AgentAccent.self, forKey: .accent) ?? .cyan
        canBeOrchestrator = try c.decodeIfPresent(Bool.self, forKey: .canBeOrchestrator) ?? false
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        isFreeBuiltin = try c.decodeIfPresent(Bool.self, forKey: .isFreeBuiltin)
    }
}

extension TokenUsageSnapshot {
    init(from decoder: Decoder) throws {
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
    init(from decoder: Decoder) throws {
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
    init(from decoder: Decoder) throws {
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
        workspaceChanges = try c.decodeIfPresent([ReviewFileChange].self, forKey: .workspaceChanges)
        reviewReceipt = try c.decodeIfPresent(ReviewReceipt.self, forKey: .reviewReceipt)
    }
}

extension WatchdogConfig {
    init(from decoder: Decoder) throws {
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
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "新任务"
        folderName = try c.decodeIfPresent(String.self, forKey: .folderName) ?? id.uuidString
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        messages = try c.decodeIfPresent([ChatMessage].self, forKey: .messages) ?? []
        agentSessions = try c.decodeIfPresent([String: String].self, forKey: .agentSessions) ?? [:]
        watchdog = try c.decodeIfPresent(WatchdogConfig.self, forKey: .watchdog)
        snapshotCount = try c.decodeIfPresent(Int.self, forKey: .snapshotCount) ?? 0
        compressedUpToCount = try c.decodeIfPresent(Int.self, forKey: .compressedUpToCount)
        verifiedCompressionThrough = try c.decodeIfPresent(Int.self, forKey: .verifiedCompressionThrough)
        verifiedCompressionBrief = try c.decodeIfPresent(String.self, forKey: .verifiedCompressionBrief)
        memberIds = try c.decodeIfPresent([String].self, forKey: .memberIds)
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
