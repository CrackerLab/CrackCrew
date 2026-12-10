using System.Text.RegularExpressions;

namespace CrackCrew.Core;

/// <summary>
/// Overnight Watchdog Engine &amp; Implicit Review Intent Detector (WatchdogService.swift):
/// fires periodically on a timer, collects compact telemetry + file changes of the target AI,
/// asks the supervisor AI in read-only mode to judge HEALTHY vs STUCK, and hard-kills a stuck CLI
/// for a clean-session restart (capped by maxRestarts).
/// </summary>
public sealed class WatchdogService
{
    public static readonly int MaximumIntervalMinutes = 365 * 24 * 60;

    public static int ValidInterval(int minutes) => Math.Min(Math.Max(1, minutes), MaximumIntervalMinutes);

    private readonly object _gate = new();
    private readonly Dictionary<Guid, Timer> _timers = [];
    private IDisposable? _sleepAssertion;

    public void SyncSleepAssertion(bool anyActive)
    {
        lock (_gate)
        {
            if (anyActive && _sleepAssertion == null)
            {
                // WIN: `ProcessInfo.beginActivity([.idleSystemSleepDisabled, ...])` becomes the
                // SetThreadExecutionState lease held by PowerManagement.
                _sleepAssertion = PowerManagement.BeginActivity();
            }
            else if (!anyActive && _sleepAssertion is { } assertion)
            {
                assertion.Dispose();
                _sleepAssertion = null;
            }
        }
    }

    public void Schedule(Guid roomId, int intervalMinutes, Action onTick)
    {
        Stop(roomId);
        var seconds = (double)(ValidInterval(intervalMinutes) * 60);
        var timer = new Timer(_ =>
        {
            // Swift schedules the tick through `Task { @MainActor in onTick() }` — an asynchronous
            // hop onto the main actor; `MainActor.Post` is the same hop (inline when no dispatcher).
            MainActor.Post(() => onTick());
        }, null, TimeSpan.FromSeconds(seconds), TimeSpan.FromSeconds(seconds));
        lock (_gate)
        {
            _timers[roomId] = timer;
        }
        SyncSleepAssertion(anyActive: TimersCount() > 0);
    }

    public void Stop(Guid roomId)
    {
        Timer? timer;
        lock (_gate)
        {
            if (_timers.Remove(roomId, out var found)) timer = found;
            else timer = null;
        }
        timer?.Dispose();
        SyncSleepAssertion(anyActive: TimersCount() > 0);
    }

    public void StopAll()
    {
        List<Timer> timers;
        lock (_gate)
        {
            timers = [.. _timers.Values];
            _timers.Clear();
        }
        foreach (var timer in timers) timer.Dispose();
        SyncSleepAssertion(anyActive: false);
    }

    private int TimersCount()
    {
        lock (_gate) return _timers.Count;
    }

    /// Parses supervisor verdict from structured lines.
    public static (bool IsStuck, string Summary, string Correction)? ParseVerdict(string text)
    {
        var verdicts = new List<bool>();
        var summary = "";
        var correction = "";

        foreach (var rawLine in text.Split('\n'))
        {
            var line = rawLine.Trim();
            var upper = line.ToUpperInvariant();
            if (upper.HasPrefix("STATUS:"))
            {
                switch (upper[7..].Trim())
                {
                    case "STUCK": verdicts.Add(true); break;
                    case "HEALTHY": verdicts.Add(false); break;
                    default: return null;
                }
            }
            else if (upper.HasPrefix("SUMMARY:"))
            {
                summary = line[8..].Trim();
            }
            else if (upper.HasPrefix("CORRECTION:"))
            {
                correction = line[11..].Trim();
            }
        }

        if (verdicts.Count != 1) return null;
        var isStuck = verdicts[0];
        if (summary.Length == 0)
        {
            summary = text.Trim();
        }
        if (isStuck && correction.Length == 0)
        {
            correction = "上一轮执行疑似陷入死循环或停滞，请换一种更直接的实现路径，先检查工作目录现有文件，再聚焦完成核心目标。";
        }
        return (isStuck, summary, correction);
    }

    /// Detects natural language watchdog requests like:
    /// "@neon 帮我做 XX；@gpt 每隔1小时检查 neon 有没有死循环".
    public static PendingWatchdogProposal? DetectWatchdogProposal(
        string text, Guid roomId, IReadOnlyList<AgentConfig> agents)
    {
        var lower = text.ToLowerInvariant();
        string[] watchdogKeywords = ["每隔", "每小时", "每1小时", "每 1 小时", "定时", "盯着", "监工", "巡检", "死循环", "检查当前状况", "卡死"];
        var matchedKeywordCount = watchdogKeywords.Count(keyword => lower.Contains(keyword, StringComparison.Ordinal));
        if (matchedKeywordCount < 2) return null;

        // Extract interval in minutes (supports "1小时", "2小时", "30分钟", "1分钟")
        var intervalMinutes = 60;
        if (FirstCapture(@"(\d+)\s*(?:个)?小时", text) is { } hourMatch && int.TryParse(hourMatch, out var h) && h > 0)
        {
            intervalMinutes = Math.Min(h, MaximumIntervalMinutes / 60) * 60;
        }
        else if (FirstCapture(@"(\d+)\s*分钟", text) is { } minMatch && int.TryParse(minMatch, out var m) && m > 0)
        {
            intervalMinutes = Math.Min(m, MaximumIntervalMinutes);
        }

        // Find mentioned agents in order of appearance
        var mentionedInOrder = new List<AgentConfig>();
        foreach (Match match in Regex.Matches(text, @"@([A-Za-z0-9_\-\u4e00-\u9fa5]+)"))
        {
            var rawHandle = match.Groups[1].Value.ToLowerInvariant();
            var agent = agents.FirstOrDefault(candidate => candidate.IsEnabled
                && (candidate.Handle.ToLowerInvariant() == rawHandle
                    || candidate.Name.ToLowerInvariant().Replace(" ", "", StringComparison.Ordinal) == rawHandle));
            if (agent is not null && !mentionedInOrder.Any(seen => seen.Id == agent.Id))
            {
                mentionedInOrder.Add(agent);
            }
        }

        if (mentionedInOrder.Count < 2) return null;
        // Convention: first @agent is the doer (e.g. @neon), second @agent is the supervisor (e.g. @gpt)
        var target = mentionedInOrder[0];
        var supervisor = mentionedInOrder[1];

        return new PendingWatchdogProposal
        {
            RoomId = roomId,
            TargetAgentId = target.Id,
            TargetName = target.Name,
            SupervisorAgentId = supervisor.Id,
            SupervisorName = supervisor.Name,
            IntervalMinutes = intervalMinutes,
            MaxRestarts = 3,
            Goal = text
        };
    }

    /// Detects explicit review/audit requests in chat so the implicit Dynamic Island review pill
    /// activates ONLY while a supervisor is actively reviewing (e.g., "@gpt 审查 @neon").
    /// Returns (supervisor, target) when the prompt is clearly an audit/review request.
    public static (AgentConfig Supervisor, AgentConfig? Target)? DetectExplicitReview(
        string text,
        IReadOnlyList<AgentConfig> mentionedAgents,
        IReadOnlyList<AgentConfig> allAgents,
        IReadOnlyList<ChatMessage> recentMessages)
    {
        var lower = text.ToLowerInvariant();
        // Handles name the participants. A handle such as @checkpoint-author is not a review request.
        var request = Regex.Replace(lower, @"@[\p{L}\p{N}_-]+", "");
        string[] reviewKeywords =
        [
            "审查", "审阅", "复核", "审计", "帮我检查", "检查一下", "检查下",
            "评审", "挑刺", "找问题", "验收", "把关"
        ];
        var englishReview = Regex.IsMatch(request, @"\b(?:review|audit|inspect|check)\b");
        if (!englishReview && !reviewKeywords.Any(request.Contains))
        {
            return null;
        }

        // Never hijack a multi-step collaboration / creation / editing workflow into a read-only single-turn review!
        if (mentionedAgents.Count > 2) return null;
        var knownHandles = new HashSet<string>(
            allAgents.Where(agent => agent.IsEnabled).Select(agent => agent.Handle.ToLowerInvariant()),
            StringComparer.Ordinal);
        if (ControlProtocolParser.ExtractNaturalNumberedPlan(text, knownHandles).Count >= 2)
        {
            return null;
        }
        string[] writeOrCreateKeywords =
        [
            "起草", "生成", "落盘", "写入", "修订", "修改", "改写", "合并", "补齐",
            "更新", "创建", "新建", "写一份", "做一份", "分两步", "分三步", "分步",
            "删除", "移除", "重命名", "移动", "替换", "重构", "切换分支"
        ];
        var englishWrite = Regex.IsMatch(request, @"\b(?:write|edit|fix|create|update|delete|remove|move|rename|replace|refactor)\b");
        // A branch-switch command in a follow-up clause is a request to change the
        // workspace. Mentions of Git syntax inside a review can stay read-only.
        var branchSwitch = Regex.IsMatch(request,
            @"(?m)(?:^\s*|[，,。;；]\s*|\b(?:then|and)\s+|(?:然后|接着|随后|再|并)\s*)(?:请\s*)?(?:(?:执行|运行)\s*|(?:run|execute)\s+)?`?git[ \t]+(?:checkout|switch)\b(?![ \t]+(?:-h|--help)\b)");
        if (englishWrite || branchSwitch || writeOrCreateKeywords.Any(request.Contains))
        {
            return null;
        }

        // Need an explicit supervisor (first mentioned agent, e.g. @gpt in "@gpt 审查 @neon")
        var supervisor = mentionedAgents.FirstOrDefault();
        if (supervisor is null) return null;

        // Target is either the second mentioned agent (e.g. "@gpt 审查 @neon"),
        // an agent referenced by name/handle in the text, or the most recent other agent who spoke in the room.
        if (mentionedAgents.Count >= 2)
        {
            return (supervisor, mentionedAgents[1]);
        }

        var otherMentionedByName = allAgents.FirstOrDefault(agent =>
            agent.IsEnabled && agent.Id != supervisor.Id
            && (lower.Contains(agent.Handle.ToLowerInvariant(), StringComparison.Ordinal)
                || lower.Contains(agent.Name.ToLowerInvariant(), StringComparison.Ordinal)));
        if (otherMentionedByName is { } namedTarget)
        {
            return (supervisor, namedTarget);
        }

        var lastOtherMsg = recentMessages.LastOrDefault(message =>
            message.SenderType == MessageSenderType.Agent && message.AgentId is not null
            && message.AgentId != supervisor.Id && message.ReviewReceipt == null && !message.IsStreaming
            && (!message.IsError || message.FileCards.Count > 0 || (message.WorkspaceChanges?.Count ?? 0) > 0));
        if (lastOtherMsg is { } found && allAgents.FirstOrDefault(agent => agent.Id == found.AgentId) is { } lastAgent)
        {
            return (supervisor, lastAgent);
        }

        return (supervisor, null);
    }

    private static string? FirstCapture(string pattern, string text)
    {
        var match = Regex.Match(text, pattern);
        return match.Success && match.Groups.Count > 1 ? match.Groups[1].Value : null;
    }
}
