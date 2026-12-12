namespace CrackCrew.Core;

/// Swift `Mutex<Batch>`: a tiny value buffer that folds streaming callbacks between main-actor drains.
public sealed class PendingChatEvents
{
    public sealed class Batch
    {
        public string Text = "";
        public string Thinking = "";
        public List<string> Activities = [];
        public TokenUsageSnapshot? LiveUsage;
    }

    private readonly object _gate = new();
    private Batch _batch = new();

    public void AppendText(string text)
    {
        lock (_gate) { _batch.Text += text; }
    }

    public void AppendThinking(string thinking)
    {
        lock (_gate) { _batch.Thinking += thinking; }
    }

    public void AppendActivity(string activity)
    {
        lock (_gate) { _batch.Activities.Add(activity); }
    }

    public void UpdateUsage(TokenUsageSnapshot usage)
    {
        lock (_gate) { _batch.LiveUsage = usage; }
    }

    public Batch Drain()
    {
        lock (_gate)
        {
            var current = _batch;
            _batch = new Batch();
            return current;
        }
    }
}

/// Main-actor confined (`@MainActor`); every member runs on the WPF dispatcher thread. One caller
/// is exempt and hop-free: the 33 ms stream poller folds its batches in from the thread pool, so
/// `Append` serializes its read-modify-write with a lock — otherwise the final drain on the main
/// thread and the last poller batch could each overwrite the other's text (Swift serialized both
/// sides on the main actor).
public sealed class LiveChatMessage : ObservableObject
{
    private readonly object _gate = new();

    public Guid RoomId { get; }
    public DateTimeOffset StartedAt { get; }

    private ChatMessage _message;
    public ChatMessage Message => _message;

    private DateTimeOffset _lastEventAt;
    public DateTimeOffset LastEventAt => _lastEventAt;

    private DateTimeOffset? _firstStreamAt;
    public DateTimeOffset? FirstStreamAt => _firstStreamAt;

    private int _streamedChars;
    public int StreamedChars => _streamedChars;

    private int _liveThinkingTokens;
    public int LiveThinkingTokens => _liveThinkingTokens;

    private int _liveOutputTokens;
    public int LiveOutputTokens => _liveOutputTokens;

    public LiveChatMessage(ChatMessage message, Guid roomId, DateTimeOffset? startedAt = null)
    {
        _message = message;
        RoomId = roomId;
        StartedAt = startedAt ?? Dates.Now;
        _lastEventAt = StartedAt;
    }

    public void Append(PendingChatEvents.Batch batch)
    {
        var hasDelta = batch.Text.Length > 0 || batch.Thinking.Length > 0 || batch.Activities.Count > 0 || batch.LiveUsage is not null;
        if (!hasDelta) return;

        lock (_gate)
        {
            AppendLocked(batch);
        }
    }

    private void AppendLocked(PendingChatEvents.Batch batch)
    {
        var now = Dates.Now;
        SetProperty(ref _lastEventAt, now);
        // The Swift copy-on-write struct copy deep-copies the activity array; copy it explicitly here
        // so appending never mutates the stored message.
        var updated = _message;
        updated.Activities = new ValueList<ToolActivity>(updated.Activities);

        if (batch.Thinking.Length > 0)
        {
            if (_firstStreamAt is null) SetProperty(ref _firstStreamAt, now);
            SetProperty(ref _streamedChars, _streamedChars + Text.Count(batch.Thinking));
            var current = updated.ThinkingContent ?? "";
            var merged = current + batch.Thinking;
            updated.ThinkingContent = Text.Count(merged) > 8000 ? Text.Suffix(merged, 8000) : merged;
        }

        if (batch.Text.Length > 0)
        {
            if (_firstStreamAt is null) SetProperty(ref _firstStreamAt, now);
            SetProperty(ref _streamedChars, _streamedChars + Text.Count(batch.Text));
            updated.Content += batch.Text;
        }

        foreach (var label in batch.Activities)
        {
            if (updated.Activities.Count == 0 || updated.Activities[^1].Label != label)
            {
                updated.Activities.Add(new ToolActivity { Label = label });
            }
        }

        if (batch.LiveUsage is { } usage)
        {
            if (usage.ThinkingTokens > _liveThinkingTokens)
            {
                SetProperty(ref _liveThinkingTokens, usage.ThinkingTokens);
            }
            if (usage.OutputTokens > _liveOutputTokens)
            {
                SetProperty(ref _liveOutputTokens, usage.OutputTokens);
            }
        }

        SetProperty(ref _message, updated);
    }

    /// Estimated real-time token/sec throughput once thinking or answer streaming has started.
    public double? EstimatedTokensPerSecond(DateTimeOffset now)
    {
        if (_firstStreamAt is not { } first) return null;
        var span = Math.Max(0.6, Dates.Since(now, first));
        var reportedTokens = _liveOutputTokens + _liveThinkingTokens;
        var approxFromChars = Text.Int(_streamedChars * 0.72);
        var effective = Math.Max(reportedTokens, approxFromChars);
        if (effective < 4) return null;
        return effective / span;
    }
}
