using System.Text.Json.Serialization;

namespace CrackCrew.Core;

// MARK: - Value-semantic collections
//
// Swift models are structs: copying a room copies its arrays, and `==` compares element by element.
// C# records compare members through EqualityComparer<T>.Default, so collections derive from List /
// Dictionary (ergonomic, JSON-serializable) but also implement structural equality.

public class ValueList<T> : List<T>, IEquatable<ValueList<T>>
{
    public ValueList() { }
    public ValueList(IEnumerable<T> items) : base(items) { }

    public bool Equals(ValueList<T>? other) => other is not null && Enumerable.SequenceEqual<T>(this, other);

    public override bool Equals(object? obj) => Equals(obj as ValueList<T>);

    public override int GetHashCode()
    {
        var hash = new HashCode();
        foreach (var item in this) hash.Add(item);
        return hash.ToHashCode();
    }
}

public class ValueMap<TKey, TValue> : Dictionary<TKey, TValue>, IEquatable<ValueMap<TKey, TValue>>
    where TKey : notnull
{
    public ValueMap() { }
    public ValueMap(IDictionary<TKey, TValue> items) : base(items) { }
    public ValueMap(IEnumerable<KeyValuePair<TKey, TValue>> items) : base(items.ToDictionary(p => p.Key, p => p.Value)) { }

    public bool Equals(ValueMap<TKey, TValue>? other)
    {
        if (other is null || Count != other.Count) return false;
        foreach (var pair in this)
        {
            if (!other.TryGetValue(pair.Key, out var value)) return false;
            if (!EqualityComparer<TValue>.Default.Equals(pair.Value, value)) return false;
        }
        return true;
    }

    public override bool Equals(object? obj) => Equals(obj as ValueMap<TKey, TValue>);

    public override int GetHashCode()
    {
        var hash = new HashCode();
        foreach (var pair in this) { hash.Add(pair.Key); hash.Add(pair.Value); }
        return hash.ToHashCode();
    }
}

// MARK: - Execution Permission & Sandbox Tier

public enum ExecutionPermissionMode
{
    Safe,   // Read-only plan mode + OS sandbox (Default)
    Auto,   // Workspace-write OS sandbox + auto-approve inside task dir (Recommended default)
    Turbo,  // Unsandboxed full access (Explicit user opt-in)
}

public static class ExecutionPermissionModeExtensions
{
    public static string RawValue(this ExecutionPermissionMode mode) => mode switch
    {
        ExecutionPermissionMode.Safe => "safe",
        ExecutionPermissionMode.Auto => "auto",
        _ => "turbo"
    };

    public static string ShortTitle(this ExecutionPermissionMode mode) => mode switch
    {
        ExecutionPermissionMode.Safe => "安全",
        ExecutionPermissionMode.Auto => "自动",
        _ => "全权"
    };

    public static string BadgeSubtitle(this ExecutionPermissionMode mode) => mode switch
    {
        ExecutionPermissionMode.Safe => "Default · 只读沙盒",
        ExecutionPermissionMode.Auto => "Auto · 任务目录沙盒",
        _ => "Turbo · 无沙盒全权"
    };

    public static string Description(this ExecutionPermissionMode mode) => mode switch
    {
        ExecutionPermissionMode.Safe => "只读分析、出方案与审稿，不修改文件、不执行破坏性命令。",
        ExecutionPermissionMode.Auto => "锁死在当前任务子目录沙盒内自动放行读写，适合日常协作与夜间挂机。",
        _ => "放开目录沙盒与终端限制，可跨目录操作和装包，仅在信任工程任务时开启。"
    };

    /// SF Symbol name kept for parity; the Windows UI maps it to its own glyph.
    public static string IconName(this ExecutionPermissionMode mode) => mode switch
    {
        ExecutionPermissionMode.Safe => "lock.shield",
        ExecutionPermissionMode.Auto => "checkmark.shield",
        _ => "bolt.shield"
    };
}

// MARK: - Driver & Agent Configuration

public enum DriverType
{
    AgyCLI,
    CodexCLI,
    OpencodeCLI,
    CustomCLI,
    OpenAIAPI
}

public static class DriverTypeExtensions
{
    public static string RawValue(this DriverType driver) => driver switch
    {
        DriverType.AgyCLI => "agy_cli",
        DriverType.CodexCLI => "codex_cli",
        DriverType.OpencodeCLI => "opencode_cli",
        DriverType.CustomCLI => "custom_cli",
        _ => "openai_api"
    };

    public static string DisplayName(this DriverType driver) => driver switch
    {
        DriverType.AgyCLI => "Antigravity CLI (agy)",
        DriverType.CodexCLI => "Codex CLI (codex)",
        DriverType.OpencodeCLI => "OpenCode CLI (opencode)",
        DriverType.CustomCLI => "自定义本机 CLI",
        _ => "OpenAI 兼容 API 直连"
    };

    public static string ShortBadge(this DriverType driver) => driver switch
    {
        DriverType.AgyCLI => "agy",
        DriverType.CodexCLI => "codex",
        DriverType.OpencodeCLI => "opencode",
        DriverType.CustomCLI => "CLI",
        _ => "API"
    };

    public static bool IsMonitoredByQuotaView(this DriverType driver) => driver is DriverType.AgyCLI
        or DriverType.CodexCLI or DriverType.OpencodeCLI;
}

/// Accent hues of the macOS Dark Mode system palette (raw values preserved for state compatibility).
public enum AgentAccent { Cyan, Emerald, Indigo, Amber, Rose, Purple }

public static class AgentAccentExtensions
{
    public static string RawValue(this AgentAccent accent) => accent.ToString().ToLowerInvariant();

    /// sRGB components in 0...1 (Apple System Blue / Green / Indigo / Orange / Red / Purple).
    public static (double Red, double Green, double Blue) Color(this AgentAccent accent) => accent switch
    {
        AgentAccent.Cyan => (0.039, 0.518, 1.000),
        AgentAccent.Emerald => (0.188, 0.820, 0.345),
        AgentAccent.Indigo => (0.459, 0.451, 1.000),
        AgentAccent.Amber => (1.000, 0.624, 0.039),
        AgentAccent.Rose => (1.000, 0.271, 0.227),
        _ => (0.749, 0.353, 0.949)
    };

    public static string DisplayName(this AgentAccent accent) => accent switch
    {
        AgentAccent.Cyan => "海蓝",
        AgentAccent.Emerald => "森绿",
        AgentAccent.Indigo => "靛蓝",
        AgentAccent.Amber => "暖橙",
        AgentAccent.Rose => "珊瑚红",
        _ => "星紫"
    };
}

public record AgentConfig
{
    public string Id { get; set; } = "";
    /// Display name, e.g. "Neon", "GPT 6.2", "DeepSeek"
    public string Name { get; set; } = "";
    /// @handle without @, e.g. "neon", "gpt", "deepseek"
    public string Handle { get; set; } = "";
    /// Short capability label for orchestrator routing
    public string RoleSummary { get; set; } = "";
    public DriverType Driver { get; set; }
    /// Optional override; empty = auto-resolve
    public string BinaryPath { get; set; } = "";
    /// e.g. "gemini-4-neon-high", "", "deepseek/deepseek-chat"
    public string ModelId { get; set; } = "";
    /// Optional override: "low", "medium", "high", "xhigh", "max", "ultra"
    public string? ReasoningEffort { get; set; }
    /// Only for openAIAPI
    public string ApiBaseURL { get; set; } = "";
    /// Only for openAIAPI
    public string ApiKey { get; set; } = "";
    /// Only for customCLI, supports {{prompt}}
    public string CustomCommandTemplate { get; set; } = "";
    public AgentAccent Accent { get; set; }
    public bool CanBeOrchestrator { get; set; }
    public bool IsEnabled { get; set; } = true;
    public bool? IsFreeBuiltin { get; set; }

    /// Identifies built-in zero-cost OpenCode free-tier members so UI selectors can fold them neatly by default.
    [JsonIgnore]
    public bool IsFreePoolAgent => IsFreeBuiltin == true
        || Id.StartsWith("free-", StringComparison.Ordinal)
        || (Driver == DriverType.OpencodeCLI && ModelId.ToLowerInvariant().StartsWith("opencode/", StringComparison.Ordinal));

    public static List<AgentConfig> DefaultRoster()
    {
        var roster = new List<AgentConfig>
        {
            new AgentConfig
            {
                Id = "neon", Name = "Neon", Handle = "neon",
                RoleSummary = "综合统筹 · 方案审美 · 联网调研 · 长上下文",
                Driver = DriverType.AgyCLI, ModelId = "gemini-4-neon-high",
                Accent = AgentAccent.Cyan, CanBeOrchestrator = true, IsEnabled = true
            },
            new AgentConfig
            {
                Id = "gpt", Name = "GPT 6.2", Handle = "gpt",
                RoleSummary = "严谨逻辑 · 深度审计 · 排错监工 · 工程实现",
                Driver = DriverType.CodexCLI,
                Accent = AgentAccent.Emerald, CanBeOrchestrator = true, IsEnabled = true
            },
            new AgentConfig
            {
                Id = "deepseek", Name = "DeepSeek", Handle = "deepseek",
                RoleSummary = "极速高性价比 · 初稿起草 · 批量整理",
                Driver = DriverType.OpencodeCLI,
                Accent = AgentAccent.Indigo, CanBeOrchestrator = false, IsEnabled = true
            }
        };
        roster.AddRange(BuiltInFreeRoster());
        return roster;
    }

    /// All 12 verified zero-cost built-in OpenCode Zen free models (zero extra login or API key needed).
    public static List<AgentConfig> BuiltInFreeRoster()
    {
        (string Id, string Name, string Handle, string ModelId, string Role, AgentAccent Accent)[] specs =
        [
            ("free-ds-41", "DeepSeek 4.1 Free", "dsfree", "opencode/deepseek-v4.1-flash-free", "免费极速 · 综合问答与初稿", AgentAccent.Indigo),
            ("free-mimo-26", "MiMo 2.6 Free", "mimo", "opencode/mimo-v2.6-flash-free", "免费极速 · 轻量推理与文案", AgentAccent.Cyan),
            ("free-nemotron-fast", "Nemotron 3.5 Fast", "nemotron", "opencode/nemotron-3.5-lightning-free", "免费高速 · 长文本整理与提取", AgentAccent.Emerald),
            ("free-nemotron-vl", "Nemotron 3.5 VL", "nemotronvl", "opencode/nemotron-3.5-super-vl-free", "免费多模态 · 视觉与图文理解", AgentAccent.Emerald),
            ("free-flint-40b", "Flint 40B Free", "flint", "opencode/flint-40b-free", "免费通用 · 中等规模均衡对话", AgentAccent.Amber),
            ("free-hy4-flash", "HY4 Flash Free", "hy4", "opencode/hy4-flash-free", "免费极速 · 中文润色与改写", AgentAccent.Cyan),
            ("free-big-pickle", "Big Pickle Free", "bigpickle", "opencode/big-pickle", "免费实验 · 创意发散与头脑风暴", AgentAccent.Purple),
            ("free-iceman", "Iceman Free", "iceman", "opencode/iceman-free", "免费实验 · 冷静结构化分析", AgentAccent.Cyan),
            ("free-seaglass", "Seaglass Alpha", "seaglass", "opencode/seaglass-alpha-free", "免费预览 · 轻快问答与摘要", AgentAccent.Indigo),
            ("free-savant", "SubQ Savant 1.4", "savant", "opencode/subq-savant-1.4-free", "免费拆解 · 子问题分步推理", AgentAccent.Purple),
            ("free-tidepool", "Tidepool Alpha", "tidepool", "opencode/tidepool-alpha-free", "免费预览 · 通用协作与补充", AgentAccent.Amber),
            ("free-tinsel", "Tinsel Alpha", "tinsel", "opencode/tinsel-alpha-free", "免费预览 · 轻量表达与润色", AgentAccent.Rose)
        ];

        return specs.Select(spec => new AgentConfig
        {
            Id = spec.Id,
            Name = spec.Name,
            Handle = spec.Handle,
            RoleSummary = spec.Role,
            Driver = DriverType.OpencodeCLI,
            ModelId = spec.ModelId,
            Accent = spec.Accent,
            CanBeOrchestrator = false,
            IsEnabled = true,
            IsFreeBuiltin = true
        }).ToList();
    }
}

// MARK: - Runtime Agent Status & Implicit Active Review

/// Swift enum with associated values; `case .thinking` becomes `state is AgentRuntimeState.Thinking`.
public abstract record AgentRuntimeState
{
    public sealed record IdleState : AgentRuntimeState;

    public sealed record Thinking(DateTimeOffset StartedAt, string LatestActivity) : AgentRuntimeState;

    public sealed record RateLimited(DateTimeOffset? RetryAt, string Detail) : AgentRuntimeState;

    public sealed record Failure(string Message) : AgentRuntimeState;

    public static readonly AgentRuntimeState Idle = new IdleState();

    public bool IsBusy => this is Thinking;
}

public enum ReviewKind
{
    /// Explicit peer review / audit request in chat (e.g. "@gpt 审查 @neon")
    ExplicitReview,
    /// Periodic Watchdog health inspection
    WatchdogCheckup
}

/// Implicit Dynamic Island review state — non-null ONLY while a supervisor is actively reviewing or auditing.
public record ActiveReviewState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public Guid RoomId { get; set; }
    public ReviewKind Kind { get; set; }
    public string SupervisorAgentId { get; set; } = "";
    public string SupervisorName { get; set; } = "";
    public string? TargetAgentId { get; set; }
    public string TargetName { get; set; } = "";
    public AgentAccent Accent { get; set; }
    public string StageLabel { get; set; } = "";
    public DateTimeOffset StartedAt { get; set; } = DateTimeOffset.Now;

    public string Headline => Kind == ReviewKind.ExplicitReview
        ? $"{SupervisorName} 正在审查 {TargetName}"
        : $"{SupervisorName} 正在巡检 {TargetName}";
}

// MARK: - Chat Messages & Artifacts

public enum MessageSenderType { User, Agent, System, Watchdog }

public record ToolActivity
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Label { get; set; } = "";
    public DateTimeOffset Timestamp { get; set; } = DateTimeOffset.Now;
}

public record FileCardItem
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string FileName { get; set; } = "";
    public string RelativePath { get; set; } = "";
    public long SizeBytes { get; set; }
}

public record RelayDirective
{
    public string TargetHandle { get; set; } = "";
    public string Instruction { get; set; } = "";
}

public record TokenUsageSnapshot
{
    /// Total prompt input tokens (normalized to ALWAYS include `CacheReadTokens`).
    public int InputTokens { get; set; }
    /// Completion output tokens.
    public int OutputTokens { get; set; }
    /// Reasoning / thinking tokens (subset or extra reported by CLI).
    public int ThinkingTokens { get; set; }
    /// Prompt tokens served from provider prefix cache.
    public int CacheReadTokens { get; set; }
    /// Prompt tokens written into cache (when reported separately, e.g. OpenCode/Anthropic).
    public int CacheWriteTokens { get; set; }
    /// Total billed/counted tokens.
    public int TotalTokens { get; set; }
    /// Optional provider-reported USD cost.
    public double? CostUSD { get; set; }

    [JsonIgnore]
    public int UncachedInputTokens => Math.Max(0, InputTokens - CacheReadTokens);

    /// Fraction in 0...1 representing prompt cache hit ratio (`cacheRead / input`).
    [JsonIgnore]
    public double CacheHitRate => InputTokens <= 0 ? 0 : Math.Min(1.0, Math.Max(0.0, (double)CacheReadTokens / InputTokens));

    [JsonIgnore]
    public int EffectiveTotalTokens => TotalTokens > 0 ? TotalTokens : InputTokens + OutputTokens;

    [JsonIgnore]
    public bool HasData => EffectiveTotalTokens > 0 || InputTokens > 0 || OutputTokens > 0 || CacheReadTokens > 0;
}

public enum UsagePurpose
{
    Conversation,
    Title,
    Compression,
    Watchdog,
    WatchdogRestart
}

public record UsageLedgerEntry
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public DateTimeOffset Timestamp { get; set; } = DateTimeOffset.Now;
    public Guid RoomId { get; set; }
    public string RoomTitle { get; set; } = "";
    public string AgentId { get; set; } = "";
    public string AgentName { get; set; } = "";
    public DriverType Driver { get; set; }
    public string ModelId { get; set; } = "";
    public TokenUsageSnapshot Usage { get; set; } = new();
    public double DurationSeconds { get; set; }
    public bool IsFreePool { get; set; }
    public UsagePurpose? Purpose { get; set; }
    public bool? UsageReported { get; set; }
}

public record ChatMessage
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public MessageSenderType SenderType { get; set; }
    public string? AgentId { get; set; }
    public string SenderName { get; set; } = "";
    public string Content { get; set; } = "";
    public string? ThinkingContent { get; set; }
    public ValueList<ToolActivity> Activities { get; set; } = [];
    public ValueList<FileCardItem> FileCards { get; set; } = [];
    public string? RelayTarget { get; set; }
    public bool IsStreaming { get; set; }
    public bool IsError { get; set; }
    public DateTimeOffset Timestamp { get; set; } = DateTimeOffset.Now;
    public double? DurationSeconds { get; set; }
    public string? ResolvedModel { get; set; }
    public string? ResolvedReasoningEffort { get; set; }
    public TokenUsageSnapshot? Usage { get; set; }
    public Guid? SourceUserMessageID { get; set; }
    public ValueList<ReviewFileChange>? WorkspaceChanges { get; set; }
    public ReviewReceipt? ReviewReceipt { get; set; }
}

// MARK: - Watchdog Configuration & State

public record WatchdogConfig
{
    public bool IsEnabled { get; set; }
    public string TargetAgentId { get; set; } = "";
    public string SupervisorAgentId { get; set; } = "";
    public int IntervalMinutes { get; set; } = 60;
    public int MaxRestarts { get; set; } = 3;
    public int RestartsUsed { get; set; }
    public string OriginalGoal { get; set; } = "";
    public DateTimeOffset? LastCheckAt { get; set; }
    public DateTimeOffset? NextCheckAt { get; set; }
    public string? LastVerdict { get; set; }
    public bool? LocalFirst { get; set; }
}

public record PendingWatchdogProposal
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public required Guid RoomId { get; init; }
    public string TargetAgentId { get; set; } = "";
    public string TargetName { get; set; } = "";
    public string SupervisorAgentId { get; set; } = "";
    public string SupervisorName { get; set; } = "";
    public int IntervalMinutes { get; set; }
    public int MaxRestarts { get; set; } = 3;
    public string Goal { get; set; } = "";
}

public record RoomContextMetrics
{
    public int EstimatedTokens { get; set; }
    public int ActiveMessageCount { get; set; }

    /// Implicit display threshold: stays 100% hidden on short chats; surfaces subtly once context gets heavy.
    [JsonIgnore]
    public bool ShouldSurfaceHint => EstimatedTokens >= 12_000 || ActiveMessageCount >= 16;

    [JsonIgnore]
    public string FormattedTokens => EstimatedTokens < 1000
        ? EstimatedTokens.ToString()
        : (EstimatedTokens / 1000.0).ToString("0.0K", System.Globalization.CultureInfo.InvariantCulture);
}

// MARK: - Task Plan / Floating Todo List (Implicit Multi-Step Progress Board)

public enum TodoItemStatus { Pending, InProgress, Done }

public record TaskTodoItem
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Title { get; set; } = "";
    public TodoItemStatus Status { get; set; } = TodoItemStatus.Pending;
    public string? AssigneeHandle { get; set; }

    public static ValueList<TaskTodoItem> Merging(
        IReadOnlyList<TaskTodoItem> incoming, IReadOnlyList<TaskTodoItem> existing, bool replacingPlan)
    {
        var plan = replacingPlan ? [] : new ValueList<TaskTodoItem>(existing);
        var matched = new HashSet<Guid>();
        foreach (var original in incoming)
        {
            var step = original;
            var candidates = existing.Where(item =>
                item.Title == step.Title &&
                (step.AssigneeHandle == null ||
                 string.Equals(item.AssigneeHandle?.ToLowerInvariant(), step.AssigneeHandle?.ToLowerInvariant(), StringComparison.Ordinal)))
                .ToList();
            if (candidates.Count == 1)
            {
                var previous = candidates[0];
                if (matched.Add(previous.Id))
                {
                    step = step with { Id = previous.Id, AssigneeHandle = step.AssigneeHandle ?? previous.AssigneeHandle };
                }
                else if (!replacingPlan)
                {
                    continue;
                }
            }
            else if (!replacingPlan && candidates.Count > 0)
            {
                continue;
            }

            var position = plan.FindIndex(item => item.Id == step.Id);
            if (position >= 0) plan[position] = step;
            else plan.Add(step);
        }
        return plan;
    }
}

// MARK: - Task Room (1 Room = 1 Isolated Shared Subdirectory)

public record CheckpointChatTurn
{
    public required Guid ReplyID { get; init; }
    public Guid? UserMessageID { get; init; }
    public ValueList<TaskTodoItem>? TodosBefore { get; init; }
    public ValueList<TaskTodoItem>? TodosAfter { get; init; }
}

public record TaskRoom
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Title { get; set; } = "";
    public string FolderName { get; set; } = "";
    public DateTimeOffset CreatedAt { get; set; } = DateTimeOffset.Now;
    public DateTimeOffset UpdatedAt { get; set; } = DateTimeOffset.Now;
    public ValueList<ChatMessage> Messages { get; set; } = [];
    /// agentId -> CLI session/conversation ID
    public ValueMap<string, string> AgentSessions { get; set; } = [];
    public WatchdogConfig? Watchdog { get; set; }
    public int SnapshotCount { get; set; }
    public int? CompressedUpToCount { get; set; }
    public int? VerifiedCompressionThrough { get; set; }
    public string? VerifiedCompressionBrief { get; set; }
    /// Per-room group roster (null = all enabled agents for backwards compatibility)
    public ValueList<string>? MemberIds { get; set; }
    /// True once background auto-title summarization has run
    public bool? HasAutoTitled { get; set; }
    /// Implicit multi-step task checklist (null/empty = completely hidden)
    public ValueList<TaskTodoItem>? Todos { get; set; }
    public ValueMap<Guid, CheckpointChatTurn>? CheckpointTurns { get; set; }
    public string? LastAppliedUndo { get; set; }
}

// MARK: - Persisted App Config

public record PersistedAppState
{
    public ValueList<AgentConfig> Agents { get; set; } = [];
    public string ActiveOrchestratorId { get; set; } = "";
    public int MaxAutoHops { get; set; }
    public ValueList<TaskRoom> Rooms { get; set; } = [];
    public Guid? SelectedRoomId { get; set; }
    public ValueList<string>? DefaultCrewIds { get; set; }
    public ExecutionPermissionMode? PermissionMode { get; set; }
}

// MARK: - CLI Error Classification

public enum RunnerErrorKind
{
    None,
    RateLimited,
    AuthExpired,
    Network,
    Cancelled,
    Generic
}

public record RunnerResult
{
    public string FinalText { get; set; } = "";
    public string? SessionId { get; set; }
    public ValueList<ToolActivity> Activities { get; set; } = [];
    public RunnerErrorKind ErrorKind { get; set; }
    public string? ErrorMessage { get; set; }
    public double DurationSeconds { get; set; }
    public string? ResolvedModel { get; set; }
    public string? ResolvedReasoningEffort { get; set; }
    public TokenUsageSnapshot? Usage { get; set; }
    public string ThinkingText { get; set; } = "";
}

// MARK: - Review evidence records (ReviewEvidence.swift)

public enum ReviewFileChangeKind { Added, Modified, Deleted, Recorded }

public static class ReviewFileChangeKindExtensions
{
    public static string RawValue(this ReviewFileChangeKind kind) => kind switch
    {
        ReviewFileChangeKind.Added => "added",
        ReviewFileChangeKind.Modified => "modified",
        ReviewFileChangeKind.Deleted => "deleted",
        _ => "recorded"
    };

    public static string Label(this ReviewFileChangeKind kind) => kind switch
    {
        ReviewFileChangeKind.Added => "新建",
        ReviewFileChangeKind.Modified => "修改",
        ReviewFileChangeKind.Deleted => "删除",
        _ => "历史文件卡片"
    };
}

public record ReviewFileChange
{
    public required string Path { get; init; }
    public ReviewFileChangeKind Kind { get; init; }
}

public record ReviewReceipt
{
    public string? TargetAgentID { get; init; }
    public Guid? SubjectReplyID { get; init; }
    public Guid? SubjectRequestID { get; init; }
    public ValueList<string> NamedPaths { get; init; } = [];
}

// Raw names of the persisted enums (Swift `enum: String` cases).

public static class RawEnumNames
{
    public static string RawValue(this ReviewKind kind) => kind == ReviewKind.ExplicitReview ? "explicitReview" : "watchdogCheckup";
    public static string RawValue(this MessageSenderType type) => type.ToString().ToLowerInvariant();
    public static string RawValue(this UsagePurpose purpose) => purpose switch
    {
        UsagePurpose.Conversation => "conversation",
        UsagePurpose.Title => "title",
        UsagePurpose.Compression => "compression",
        UsagePurpose.Watchdog => "watchdog",
        _ => "watchdogRestart"
    };
    public static string RawValue(this TodoItemStatus status) => status switch
    {
        TodoItemStatus.Pending => "pending",
        TodoItemStatus.InProgress => "inProgress",
        _ => "done"
    };
}
