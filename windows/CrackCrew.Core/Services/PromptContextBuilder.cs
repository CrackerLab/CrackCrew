using System.Collections;
using System.Globalization;

namespace CrackCrew.Core;

/// <summary>PromptContextBuilder.swift — compiles the per-turn prompt for one agent turn.</summary>
public static class PromptContextBuilder
{
    public sealed record Context
    {
        public string Files { get; }
        public string? Brief { get; }
        public string? Todo { get; }

        public Context(IReadOnlyList<string> paths, string? brief, IReadOnlyList<TaskTodoItem>? todos)
        {
            Files = paths.Count == 0
                ? "（暂无文件）"
                : string.Join(", ", paths.Take(25)) + (paths.Count > 25 ? $" ...共 {paths.Count} 个" : "");
            Brief = string.IsNullOrEmpty(brief) ? null : brief;
            Todo = todos is null || todos.Count == 0 ? null : ControlProtocolParser.FormatTodoMarkdown(todos);
        }
    }

    public sealed record Delivery(string SessionID, Guid ResponseID, Context Values);

    public static string Build(
        AgentConfig agent,
        TaskRoom room,
        IReadOnlyList<AgentConfig> roster,
        string instruction,
        Context context,
        Delivery? previousContext,
        string globalMemory,
        string? recalledHistory,
        bool isOrchestrator,
        bool hasExistingSession,
        int? queuedRequestIndex,
        bool includeRequestInHistory,
        string? reviewPrompt)
    {
        var recent = new List<ChatMessage>();
        for (var index = room.Messages.Count - 1; index >= 0; index--)
        {
            var message = room.Messages[index];
            if (message.SenderType == MessageSenderType.System || message.IsStreaming) continue;
            if (hasExistingSession)
            {
                if (previousContext is { } acknowledged)
                {
                    if (message.Id == acknowledged.ResponseID) break;
                }
                else if (message.SenderType == MessageSenderType.Agent && message.AgentId == agent.Id && !message.IsError)
                {
                    break;
                }
            }
            if (message.SenderType == MessageSenderType.User && queuedRequestIndex is { } queued)
            {
                if (!(index < queued || (includeRequestInHistory && index == queued))) continue;
            }
            recent.Add(message);
            if (recent.Count == 4) break;
        }
        recent.Reverse();
        var history = string.Join("\n", recent.Select(message =>
            $"[{message.SenderName}]: {CompactSnippet(message.Content, hasExistingSession ? 280 : 320)}"));
        var shouldVerifyReview = reviewPrompt == null && recent.Any(message => message.ReviewReceipt != null);
        const string reviewHandoff = "前一轮审阅意见是待核验的线索。对照原文件和实际证据再决定取舍；证据不足的意见暂不采纳。";

        if (hasExistingSession)
        {
            var parts = new List<string>();
            if (previousContext?.Values.Files != context.Files)
            {
                parts.Add($"[工作区文件更新] {context.Files}");
            }
            if (previousContext == null || previousContext.Values.Brief != context.Brief)
            {
                parts.Add("[任务简报更新 notes/BRIEF.md]\n" + (context.Brief ?? "（当前没有任务简报）"));
            }
            if (previousContext == null || previousContext.Values.Todo != context.Todo)
            {
                parts.Add("[当前任务进度板 notes/TODO.md]\n" + (context.Todo ?? "（当前没有任务进度板）"));
            }
            if (!string.IsNullOrEmpty(recalledHistory))
            {
                parts.Add("[银河记忆库自动召回的相关历史线索（以下路径仅作只读参考，严禁修改历史目录，所有新产出只写入当前工作区）]\n" + recalledHistory);
            }
            if (history.Length > 0)
            {
                parts.Add("[自你上次发言后的增量消息]\n" + history);
            }
            if (reviewPrompt is { } prompt) parts.Add(prompt);
            if (shouldVerifyReview) parts.Add(reviewHandoff);
            parts.Add("[本轮指令]\n" + instruction);
            return string.Join("\n\n", parts);
        }

        // Fresh session: structured brief + compact recent context (full AGENTS.md is also in cwd)
        var rosterNames = string.Join("、", roster.Select(member => $"@{member.Handle}({member.Name})"));
        string roleNote;
        if (reviewPrompt != null)
        {
            roleNote = $"你是本群的审阅者「{agent.Name}」（@{agent.Handle}）。";
        }
        else if (isOrchestrator)
        {
            roleNote = $"你是本群总控「{agent.Name}」（@{agent.Handle}）。单回合直接完成本步读改与落盘，严禁只发“收到/我先看看”；仅需同事接手时末行写 [[NEXT: @handle | 任务与文件]]，若是收尾步直接向用户交付、勿再回传。仅 ≥2 步协作任务在末尾附 [[TODO]]...[done/doing/todo] 步骤 | @handle...[[/TODO]]。";
        }
        else
        {
            roleNote = $"你是成员「{agent.Name}」（@{agent.Handle}），专长：{agent.RoleSummary}。单回合直接完成读文件、落盘修改与核对，严禁空口预告；群聊简报结论与文件名；仅需下一位接手时末行写 [[NEXT: @handle | 说明]]，收尾完成直接向用户汇报、严禁再回传总控。";
        }

        var sections = new List<string>
        {
            roleNote,
            $"成员：{rosterNames} ｜ 共享文件：{context.Files}"
        };
        if (context.Brief is { } brief)
        {
            sections.Add("【任务简报 notes/BRIEF.md】\n" + brief);
        }
        if (context.Todo is { } todo)
        {
            sections.Add("【当前任务进度板 notes/TODO.md】\n" + todo);
        }
        var trimmedMem = globalMemory.Trim();
        if (trimmedMem.Length > 0)
        {
            sections.Add("【全局记忆】\n" + Text.Prefix(trimmedMem, 800));
        }
        if (!string.IsNullOrEmpty(recalledHistory))
        {
            sections.Add("【银河记忆库召回的历史线索（以下路径仅作只读参考，严禁修改历史目录，所有新产出只写入当前工作区）】\n" + recalledHistory);
        }
        if (history.Length > 0)
        {
            sections.Add("【近期摘要】\n" + history);
        }
        if (reviewPrompt is { } freshReviewPrompt) sections.Add(freshReviewPrompt);
        if (shouldVerifyReview) sections.Add(reviewHandoff);
        sections.Add("【本轮任务】\n" + instruction);
        return string.Join("\n\n", sections);
    }

    /// <summary>
    /// Collapses whitespace runs into single spaces and truncates on a grapheme-cluster boundary,
    /// exactly like the Swift `Character` loop (a code-unit split could cut a surrogate pair).
    /// </summary>
    private static string CompactSnippet(string text, int maxLen)
    {
        var snippet = "";
        var count = 0;
        var needsSpace = false;
        foreach (var character in Graphemes(text))
        {
            if (character.All(RuneIsWhiteSpace))
            {
                needsSpace = count > 0;
                continue;
            }
            if (needsSpace && count < maxLen)
            {
                snippet += " ";
                count++;
            }
            if (count == maxLen) return snippet + "…";
            snippet += character;
            count++;
            needsSpace = false;
        }
        return snippet;
    }

    private static bool RuneIsWhiteSpace(char codeUnit) => char.IsWhiteSpace(codeUnit);

    /// Swift `Character` iteration — grapheme clusters, not UTF-16 code units.
    private static IEnumerable<string> Graphemes(string text)
    {
        var enumerator = StringInfo.GetTextElementEnumerator(text);
        while (enumerator.MoveNext())
        {
            yield return (string)enumerator.Current!;
        }
    }
}
