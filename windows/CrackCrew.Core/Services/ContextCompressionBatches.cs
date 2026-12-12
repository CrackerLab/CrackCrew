namespace CrackCrew.Core;

/// <summary>
/// ContextCompressionBatches.swift — slices the conversation into batch prompts of ~6000
/// grapheme clusters, never splitting a message prefix marker mid-cluster.
/// </summary>
public sealed class ContextCompressionBatches
{
    private List<ChatMessage>.Enumerator _remaining;
    private string _currentLine = "";
    private const int BatchSize = 6_000;

    public ContextCompressionBatches(IReadOnlyList<ChatMessage> messages)
    {
        // WIN: Swift slices `messages[...]` (copy-on-write value); the C# enumerator walks the
        // caller's list, so the caller must not mutate it while compressing (the room-job closure
        // works on its own snapshot, like the Swift value copy).
        _remaining = messages.ToList().GetEnumerator();
    }

    public string? Next()
    {
        var batch = "";
        var available = BatchSize;
        while (available > 0)
        {
            if (_currentLine.Length == 0)
            {
                if (!_remaining.MoveNext()) break;
                var message = _remaining.Current;
                _currentLine = $"[{message.SenderName}]：{message.Content}\n\n";
            }
            // The Swift index arithmetic advances `available` Characters; on a grapheme boundary,
            // never inside a surrogate pair or a combining sequence.
            var stop = Text.Prefix(_currentLine, available);
            batch += stop;
            available -= Text.Count(stop);
            _currentLine = _currentLine[stop.Length..];
        }
        return batch.Length == 0 ? null : batch;
    }
}
