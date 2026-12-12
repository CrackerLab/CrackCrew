using System.Text.RegularExpressions;

namespace CrackCrew.Core;

// MARK: - ControlProtocolParser (ControlProtocolParser.swift)

public static class ControlProtocolParser
{
    public static List<AgentConfig> MentionedAgents(string text, IReadOnlyList<AgentConfig> candidates, IReadOnlyList<AgentConfig> broadcast)
    {
        var found = new List<AgentConfig>();
        var regex = new Regex(@"@([A-Za-z0-9_\-\u4e00-\u9fa5]+)");
        var matches = regex.Matches(text);
        foreach (Match m in matches)
        {
            var token = m.Groups[1].Value.Lowercased();
            if (token == "all" || token == "全体" || token == "所有人")
            {
                return broadcast.ToList();
            }
            var agent = FindAgentByHandle(token, candidates);
            if (agent is not null && !found.Any(candidate => candidate.Id == agent.Id))
            {
                found.Add(agent);
            }
        }
        return found;
    }

    public static AgentConfig? FindAgentByHandle(string raw, IReadOnlyList<AgentConfig> candidates)
    {
        var clean = raw.Trim().Replace("@", "").Lowercased();
        return candidates.FirstOrDefault(candidate =>
            candidate.IsEnabled && (
                candidate.Handle.Lowercased() == clean ||
                candidate.Id.Lowercased() == clean ||
                candidate.Name.Lowercased().Replace(" ", "") == clean
            ));
    }

    public static (string Body, List<TaskTodoItem>? Items) ParseTodoBlock(string text)
    {
        var regex = new Regex(@"(?:```[a-zA-Z]*\s*\n)?\[\[TODO\]\](.*?)\[\[/TODO\]\](?:\s*\n```)?",
            RegexOptions.Singleline | RegexOptions.IgnoreCase);
        var matches = regex.Matches(text);
        if (matches.Count == 0)
        {
            return (text, null);
        }
        var last = matches[^1];
        var inner = last.Groups[1].Value;
        var parsed = ParseTodoLines(inner);
        var stripped = text;
        for (var index = matches.Count - 1; index >= 0; index--)
        {
            var m = matches[index];
            stripped = stripped.Remove(m.Index, m.Length);
        }
        return (stripped, parsed.Count == 0 ? null : parsed);
    }

    public sealed record TrailingControls(string CleanedText, RelayDirective? RelayDirective, bool ExplicitlyCompleted);

    public static (string Body, RelayDirective? Directive) ParseRelayDirective(string text)
    {
        var control = TrailingControlLine(text);
        if (control is not { } found || MatchRelayDirective(found.Text) is not { } directive)
        {
            return (text, null);
        }
        return (text[..found.Start], directive);
    }

    /// Peels trailing `[[NEXT: ...]]` and `[[TODO-DONE: <uuid>]]` control directives in any order
    /// (separate lines, separated by blank lines, or adjacent on the final control line),
    /// while refusing quoted or fenced Markdown examples via `trailingControlLine`.
    public static TrailingControls ParseTrailingControls(string text, Guid? todoItemID)
    {
        var remaining = text;
        RelayDirective? relayDirective = null;
        var explicitlyCompleted = false;

        while (TrailingControlLine(remaining) is { } control)
        {
            var lineText = control.Text;
            if (todoItemID is { } expectedID && !explicitlyCompleted && MatchesTodoCompletion(lineText, expectedID))
            {
                explicitlyCompleted = true;
                remaining = remaining[..control.Start];
                continue;
            }
            if (relayDirective is null && MatchRelayDirective(lineText) is { } directive)
            {
                relayDirective = directive;
                remaining = remaining[..control.Start];
                continue;
            }
            if (todoItemID is { } combinedID && !explicitlyCompleted && relayDirective is null
                && MatchCombinedTrailingControls(lineText, combinedID) is { } combined)
            {
                relayDirective = combined;
                explicitlyCompleted = true;
                remaining = remaining[..control.Start];
                continue;
            }
            break;
        }

        return new TrailingControls(
            CleanedText: remaining.Trim(),
            RelayDirective: relayDirective,
            ExplicitlyCompleted: explicitlyCompleted);
    }

    private static RelayDirective? MatchRelayDirective(string line)
    {
        var regex = new Regex(@"^\[\[NEXT\s*[:：]\s*@?([A-Za-z0-9_\-\u4e00-\u9fa5]+)\s*[|｜]\s*((?:(?!\]\]).)+)\]\]$");
        var marker = regex.Match(line);
        if (!marker.Success)
        {
            return null;
        }
        var handle = marker.Groups[1].Value;
        var instruction = marker.Groups[2].Value.Trim();
        if (instruction.Length == 0)
        {
            return null;
        }
        return new RelayDirective { TargetHandle = handle, Instruction = instruction };
    }

    private static bool MatchesTodoCompletion(string line, Guid expectedID)
    {
        var regex = new Regex(@"^\[\[TODO-DONE\s*[:：]\s*([0-9A-Fa-f-]+)\]\]$", RegexOptions.IgnoreCase);
        var match = regex.Match(line);
        if (!match.Success)
        {
            return false;
        }
        return Guid.TryParse(match.Groups[1].Value, out var parsed) && parsed == expectedID;
    }

    private static RelayDirective? MatchCombinedTrailingControls(string line, Guid expectedID)
    {
        var regex = new Regex(@"\[\[(?:NEXT\s*[:：]\s*@?[A-Za-z0-9_\-\u4e00-\u9fa5]+\s*[|｜]\s*(?:(?!\]\]).)+|TODO-DONE\s*[:：]\s*[0-9A-Fa-f-]+)\]\]",
            RegexOptions.IgnoreCase);
        var matches = regex.Matches(line);
        if (matches.Count != 2)
        {
            return null;
        }

        // Ensure nothing besides whitespace separates the two directives on this line.
        var cursor = 0;
        foreach (Match match in matches)
        {
            var gap = line[cursor..match.Index];
            if (!gap.All(char.IsWhiteSpace)) return null;
            cursor = match.Index + match.Length;
        }
        var tail = line[cursor..];
        if (!tail.All(char.IsWhiteSpace)) return null;

        var first = matches[0].Value;
        var second = matches[1].Value;
        if (MatchesTodoCompletion(first, expectedID) && MatchRelayDirective(second) is { } afterDone)
        {
            return afterDone;
        }
        if (MatchRelayDirective(first) is { } beforeDone && MatchesTodoCompletion(second, expectedID))
        {
            return beforeDone;
        }
        return null;
    }

    /// The trailing control line and the character offset where it starts in `text`.
    public static (string Text, int Start)? TrailingControlLine(string text)
    {
        var finalCharacter = LastIndexWhere(text, character => !char.IsWhiteSpace(character));
        if (finalCharacter < 0) return null;
        var end = finalCharacter + 1;
        var start = LastNewlineIndex(text, end) is { } newline ? AfterNewline(text, newline, end) : 0;
        var line = text[start..end];
        var indent = 0;
        while (indent < line.Length && (line[indent] == ' ' || line[indent] == '\t')) indent++;
        if (indent >= 4 || line[..indent].Contains('\t') || !line[indent..].StartsWith("[[", StringComparison.Ordinal))
        {
            return null;
        }

        (char Marker, int Count)? openFence = null;
        foreach (var row in SplitLines(text[..start]))
        {
            var leading = 0;
            while (leading < row.Length && row[leading] == ' ') leading++;
            var trimmed = row[leading..];
            if (trimmed.Length == 0) continue;
            var marker = trimmed[0];
            if (marker != '\u0060' && marker != '~') continue;
            var count = 0;
            while (count < trimmed.Length && trimmed[count] == marker) count++;
            if (count < 3) continue;
            if (openFence is { } fence)
            {
                if (marker == fence.Marker && count >= fence.Count && trimmed[count..].All(char.IsWhiteSpace))
                {
                    openFence = null;
                }
            }
            else if (leading < 4)
            {
                openFence = (marker, count);
            }
        }
        if (openFence is not null) return null;
        return (line[indent..], start);
    }

    // MARK: - Workspace Todo lists

    public static string FormatTodoMarkdown(IReadOnlyList<TaskTodoItem> items)
    {
        var lines = new List<string> { "# 任务进度清单 (CrackCrew)", "" };
        foreach (var item in items)
        {
            var box = item.Status switch
            {
                TodoItemStatus.Done => "[x]",
                TodoItemStatus.InProgress => "[-]",
                _ => "[ ]"
            };
            if (item.AssigneeHandle is { Length: > 0 } handle)
            {
                lines.Add($"- {box} {item.Title} | @{handle}");
            }
            else
            {
                lines.Add($"- {box} {item.Title}");
            }
        }
        return string.Join("\n", lines) + "\n";
    }

    /// Tolerant parser for both `[[TODO]]` blocks and standard Markdown `- [x] / [-] / [ ]` checklists.
    public static List<TaskTodoItem> ParseTodoLines(string block)
    {
        var items = new List<TaskTodoItem>();
        var regex = new Regex(@"^(?:[-*•]\s*|\d+\.\s*)?\[([^\]]*)\]\s*(.+)$");

        foreach (var rawLine in SplitLines(block))
        {
            var line = rawLine.Trim();
            if (line.Length == 0) continue;
            var m = regex.Match(line);
            if (!m.Success) continue;

            var token = m.Groups[1].Value.Trim().Lowercased();
            var rest = m.Groups[2].Value.Trim();
            if (rest.Length == 0) continue;

            TodoItemStatus status;
            if (token is "x" or "done" or "✓" or "✔" or "完成" or "已完成")
            {
                status = TodoItemStatus.Done;
            }
            else if (token is "-" or "doing" or "in_progress" or "in-progress" or "active" or "进行中")
            {
                status = TodoItemStatus.InProgress;
            }
            else
            {
                status = TodoItemStatus.Pending;
            }

            var titlePart = rest;
            string? assignee = null;

            // Split optional trailing `| @handle` (supports half-width | and full-width ｜)
            var splitParts = rest.Split('|', '｜');
            if (splitParts.Length >= 2)
            {
                var lastSeg = splitParts[^1].Trim();
                var atIdx = lastSeg.IndexOf('@');
                if (atIdx >= 0)
                {
                    var afterAt = lastSeg[(atIdx + 1)..].Trim();
                    // `.components(separatedBy: .whitespaces).first` — the first whitespace-delimited token.
                    var tokenEnd = 0;
                    while (tokenEnd < afterAt.Length && !char.IsWhiteSpace(afterAt[tokenEnd])) tokenEnd++;
                    var cleanHandle = afterAt[..tokenEnd].Trim('(', ')', '（', '）', ',', '，', '.', '。');
                    if (cleanHandle.Length > 0)
                    {
                        assignee = cleanHandle.Lowercased();
                        titlePart = string.Join(" | ", splitParts.Take(splitParts.Length - 1)).Trim();
                    }
                }
            }

            if (titlePart.Length == 0) continue;
            items.Add(new TaskTodoItem { Title = titlePart, Status = status, AssigneeHandle = assignee });
        }
        return items;
    }

    /// Fallback extractor for natural-language numbered multi-step plans from an Orchestrator
    /// (e.g. "1. **@dsfree 起草**：...", "2. **@mimo 审阅补漏**：...", "3. **我（@hy4）终稿**：...")
    /// so lightweight/free models still reliably populate the floating Todo board without memorizing syntax!
    public static List<TaskTodoItem> ExtractNaturalNumberedPlan(string text, IReadOnlySet<string> knownHandles)
    {
        if (knownHandles.Count == 0) return [];
        var lineRegex = new Regex(@"^\s*(?:\*{0,2})?(?:第?[1-9][0-9]?[步、\.．\):：]|\([1-9]\))\s*(.+)$");
        var handleRegex = new Regex(@"@([A-Za-z0-9_\-\u4e00-\u9fa5]+)");

        var candidates = new List<TaskTodoItem>();
        var assignedCount = 0;

        foreach (var rawLine in SplitLines(text))
        {
            var line = rawLine.Trim();
            if (line.Length == 0) continue;
            var m = lineRegex.Match(line);
            if (!m.Success) continue;
            var body = m.Groups[1].Value.Trim();
            if (body.Length == 0) continue;

            // Extract first known @handle mentioned on this numbered step
            string? matchedHandle = null;
            foreach (Match hm in handleRegex.Matches(body))
            {
                var tok = hm.Groups[1].Value.Lowercased();
                if (knownHandles.Contains(tok))
                {
                    matchedHandle = tok;
                    break;
                }
            }
            if (matchedHandle is not null) assignedCount++;

            // Strip markdown bold markers & tidy into a crisp 1-line step title
            body = body.Replace("**", "").Replace("__", "").Trim();

            // Shorten overly long explanations after "：" or ":" to keep the floating card crisp
            if (Text.Count(body) > 34)
            {
                var separator = body.IndexOf('：', StringComparison.Ordinal);
                if (separator < 0) separator = body.IndexOf(':', StringComparison.Ordinal);
                if (separator >= 0)
                {
                    var head = body[..separator].Trim(' ');
                    var tail = body[(separator + "：".Length)..].Trim(' ');
                    var compactTail = Text.Prefix(tail, 24);
                    body = Text.Count(head) >= 4
                        ? $"{head}：{compactTail}{(Text.Count(tail) > 24 ? "…" : "")}"
                        : Text.Prefix(body, 34) + "…";
                }
                else
                {
                    body = Text.Prefix(body, 34) + "…";
                }
            }

            candidates.Add(new TaskTodoItem
            {
                Title = body,
                Status = candidates.Count == 0 ? TodoItemStatus.InProgress : TodoItemStatus.Pending,
                AssigneeHandle = matchedHandle
            });
        }

        // Require >= 2 numbered steps AND at least 2 explicit teammate @handle assignments
        // so normal numbered answers/lists never falsely trigger the Todo board!
        if (candidates.Count < 2 || assignedCount < 2) return [];
        return candidates.Take(8).ToList();
    }

    // MARK: - String scanning helpers (the Swift scans run on grapheme clusters; these scan
    // characters, which agrees with Swift for every newline / whitespace / marker involved here).

    private static int LastIndexWhere(string text, Func<char, bool> predicate)
    {
        for (var index = text.Length - 1; index >= 0; index--)
        {
            if (predicate(text[index])) return index;
        }
        return -1;
    }

    private static int? LastNewlineIndex(string text, int end)
    {
        for (var index = end - 1; index >= 0; index--)
        {
            if (IsNewline(text[index])) return index;
        }
        return null;
    }

    /// `String.index(after:)` over a newline: `\r\n` is one Swift Character, so skip both halves.
    private static int AfterNewline(string text, int newlineIndex, int end)
    {
        if (text[newlineIndex] == '\r' && newlineIndex + 1 < end && text[newlineIndex + 1] == '\n') return newlineIndex + 2;
        return newlineIndex + 1;
    }

    /// `split(whereSeparator: \.isNewline)` — a `\r\n` pair splits once, like a Swift Character.
    private static List<string> SplitLines(string text)
    {
        var lines = new List<string>();
        var start = 0;
        for (var index = 0; index < text.Length; index++)
        {
            if (!IsNewline(text[index])) continue;
            var end = index;
            if (text[index] == '\r' && index + 1 < text.Length && text[index + 1] == '\n') index++;
            lines.Add(text[start..end]);
            start = index + 1;
        }
        lines.Add(text[start..]);
        return lines;
    }

    private static bool IsNewline(char character) => character is '\n' or '\r' or '\v' or '\f'
        or '\u0085' or '\u2028' or '\u2029';
}
