using System.Text.RegularExpressions;

namespace CrackCrew.Core;

/// <summary>ReviewEvidence.swift — binds an explicit review turn to the subject reply it audits,
/// detects follow-up re-reviews, and renders the read-only review prompt.</summary>
public sealed class ReviewEvidence
{
    public ReviewReceipt Receipt { get; }
    public ChatMessage? Subject { get; }
    public bool IsFollowUp { get; }

    public ReviewEvidence(ActiveReviewState review, Guid? responseID, TaskRoom room, string instruction)
    {
        var target = review.TargetAgentId;
        Subject = room.Messages.LastOrDefault(message =>
            message.SenderType == MessageSenderType.Agent && !message.IsStreaming && message.ReviewReceipt == null
            && message.AgentId != review.SupervisorAgentId
            && (responseID is { } id ? message.Id == id : (target == null || message.AgentId == target))
            && (!message.IsError || message.FileCards.Count > 0 || (message.WorkspaceChanges?.Count ?? 0) > 0));
        var scope = new ReviewReceipt
        {
            TargetAgentID = Subject?.AgentId ?? target,
            SubjectReplyID = Subject?.Id,
            SubjectRequestID = Subject?.SourceUserMessageID,
            NamedPaths = new ValueList<string>(ExplicitPaths(instruction))
        };
        Receipt = scope;
        var requestedFollowUp = Regex.IsMatch(instruction,
            @"再(?:次|复核|审查|审阅|检查|看)|第二轮|二轮复核|复审|复核上次|(?i:\bfollow[- ]up\b|\bsecond\s+review\b|\bre[- ]review\b)");
        IsFollowUp = room.Messages.Reverse<ChatMessage>().Any(message =>
        {
            if (message.ReviewReceipt is not { } earlier || message.IsError || message.IsStreaming
                || earlier.TargetAgentID != scope.TargetAgentID
                || (!earlier.NamedPaths.Equals(scope.NamedPaths) && !(requestedFollowUp && scope.NamedPaths.Count == 0)))
            {
                return false;
            }
            if (scope.SubjectReplyID is { } reply && earlier.SubjectReplyID == reply) return true;
            if (scope.SubjectRequestID is { } request && earlier.SubjectRequestID == request) return true;
            return requestedFollowUp && (scope.TargetAgentID != null || scope.NamedPaths.Count > 0);
        });
    }

    private static List<string> ExplicitPaths(string instruction)
    {
        // Sorted unique path-like tokens (`Set(paths).sorted()`).
        var paths = Regex.Matches(instruction, @"[\p{L}\p{N}_./-]+\.[A-Za-z][A-Za-z0-9]{0,11}\b")
            .Select(match => match.Value)
            .Distinct(StringComparer.Ordinal)
            .OrderBy(path => path, StringComparer.Ordinal)
            .ToList();
        return paths;
    }

    public string Prompt(string targetName, IReadOnlyList<ReviewFileChange>? changes)
    {
        var result =
            $"[审阅模式] 审查「{targetName}」。以只读方式检查，并在聊天中给出结论。\n" +
            "已核实的发现须注明证据（文件路径与行号、文档位置或实际观察输出），标为高/中/低风险，写清在当前场景的触发条件和影响。\n" +
            "尚未核实的线索放进「没法核实的」，说明缺少什么证据。同根因合并成一条并列出相关位置。只有风格差异的项目不列。";
        if (IsFollowUp)
        {
            result += "\n\n[同一对象的后续复核] 只核对新改部分，报告新出现的高风险或中风险。对方已经说明保留且给出依据的设计结案，除非新证据说明它引入了新的风险。没有新问题就明确结案，停止反复派发复核。";
        }
        result += "\n\n[来源轮次的实际文件变更]";
        if (changes is null)
        {
            return result + "\n没有可核实的变更记录，按用户指定范围直接检查。";
        }
        if (changes.Count == 0)
        {
            return result + "\n该轮未记录文件改动。";
        }

        var shown = 0;
        var remainingBytes = 2_048;
        foreach (var change in changes.Take(25))
        {
            var line = "\n- " + change.Kind.Label() + " " + Text.Reflect(change.Path);
            var byteCount = System.Text.Encoding.UTF8.GetByteCount(line);
            if (byteCount > remainingBytes) break;
            result += line;
            remainingBytes -= byteCount;
            shown++;
        }
        if (shown < changes.Count)
        {
            result += $"\n另有 {changes.Count - shown} 项变更，按审查范围查看相关文件或检查点。";
        }
        return result;
    }
}
