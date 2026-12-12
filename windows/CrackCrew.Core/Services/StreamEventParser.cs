using System.Text.Json;

namespace CrackCrew.Core;

/// <summary>
/// Typed accessors standing in for Swift's `JSONSerialization` + `as?` casts on `[String: Any]`.
/// Swift casts succeed only for the exact kind (string / integer / double / object / array of
/// objects); these helpers mirror that so a JSON number reaches `as? Int` exactly when it is
/// integer valued, and an array of objects reaches `as? [[String: Any]]` only when every element
/// is an object.
/// </summary>
internal static class StreamJson
{
    /// `json[key]` — null when the key is absent.
    public static JsonElement? Field(JsonElement element, string key) =>
        element.ValueKind == JsonValueKind.Object && element.TryGetProperty(key, out var value) ? value : null;

    public static JsonElement? Field(JsonElement? element, string key) =>
        element is { } value ? Field(value, key) : null;

    /// `json[key] as? String`
    public static string? Str(JsonElement element, string key) =>
        Field(element, key) is { ValueKind: JsonValueKind.String } value ? value.GetString() : null;

    public static string? Str(JsonElement? element, string key) =>
        element is { } value ? Str(value, key) : null;

    /// `json[key] as? [String: Any]`
    public static JsonElement? Obj(JsonElement element, string key) =>
        Field(element, key) is { ValueKind: JsonValueKind.Object } value ? value : null;

    public static JsonElement? Obj(JsonElement? element, string key) =>
        element is { } value ? Obj(value, key) : null;

    /// `json[key] as? [[String: Any]]` — null unless every element is an object.
    public static JsonElement[]? ObjArray(JsonElement element, string key)
    {
        if (Field(element, key) is not { ValueKind: JsonValueKind.Array } array) return null;
        var items = array.EnumerateArray();
        foreach (var item in items)
        {
            if (item.ValueKind != JsonValueKind.Object) return null;
        }
        return array.EnumerateArray().ToArray();
    }

    public static JsonElement[]? ObjArray(JsonElement? element, string key) =>
        element is { } value ? ObjArray(value, key) : null;

    /// <summary>
    /// Swift `json[key] as? Int` on a JSONSerialization payload: the value arrives as an NSNumber, so
    /// the cast succeeds for every in-range number and truncates toward zero (12.5 → 12). The
    /// `intVal(_:_:)` helper in the Swift parser applies the same truncation explicitly.
    /// </summary>
    public static bool IntVal(JsonElement? element, out int value)
    {
        value = 0;
        if (element is not { ValueKind: JsonValueKind.Number } number) return false;
        if (number.TryGetInt32(out value)) return true;
        if (!double.TryParse(number.GetRawText(), System.Globalization.CultureInfo.InvariantCulture, out var doubleValue))
        {
            return false;
        }
        var truncated = Math.Truncate(doubleValue);
        if (truncated < int.MinValue || truncated > int.MaxValue) return false;
        value = (int)truncated;
        return true;
    }

    /// Swift `Double` cast.
    public static bool DoubleVal(JsonElement? element, out double value)
    {
        value = 0;
        if (element is not { ValueKind: JsonValueKind.Number } number) return false;
        return double.TryParse(number.GetRawText(), System.Globalization.CultureInfo.InvariantCulture, out value);
    }

    /// `String(describing:)` on a JSON value — the raw JSON text (Swift renders dictionaries with
    /// its own description syntax; the raw JSON text carries the same information).
    public static string Describe(JsonElement element) =>
        element.ValueKind switch
        {
            JsonValueKind.String => element.GetString() ?? "",
            _ => element.GetRawText()
        };
}

// MARK: - Unified NDJSON Stream Parser (Verified for agy 1.5.26, codex 0.174.0, opencode 1.19.6)

/// Result of <see cref="StreamEventParser.Consume"/> — Swift's `(textDelta:thinkingDelta:activity:usageUpdated:)` tuple.
public readonly record struct StreamConsumeResult(string? TextDelta, string? ThinkingDelta, string? Activity, bool UsageUpdated);

public sealed class StreamEventParser
{
    private readonly DriverType _driver;
    private readonly object _lock = new();
    private readonly State _state = new();

    private sealed class State
    {
        public string AccumulatedText = "";
        public string AccumulatedThinking = "";
        public string LastFullMessage = "";
        public HashSet<string> SeenActivityKeys = new(StringComparer.Ordinal);
        public Dictionary<string, int> SeenReasoningPartLengths = new(StringComparer.Ordinal);
        public string? CapturedSessionId;
        public string? CapturedError;
        public string? CapturedToolError;
        public string? CapturedModel;
        public TokenUsageSnapshot? CapturedUsage;
        public TokenUsageSnapshot AgyAccumulatedUsage = new();
        public TokenUsageSnapshot OpenCodeAccumulatedUsage = new();
        public string OpenCodeCurrentStepText = "";
        public string OpenCodeFinalStopText = "";
        public bool ConfirmedCompletion;
    }

    public bool ConfirmedCompletion { get { lock (_lock) return _state.ConfirmedCompletion; } }

    public string? CapturedSessionId { get { lock (_lock) return _state.CapturedSessionId; } }

    public string? CapturedError { get { lock (_lock) return _state.CapturedError; } }

    public string? CapturedToolError { get { lock (_lock) return _state.CapturedToolError; } }

    public string? CapturedModel { get { lock (_lock) return _state.CapturedModel; } }

    public TokenUsageSnapshot? CapturedUsage
    {
        get
        {
            lock (_lock)
            {
                if (_state.CapturedUsage is { } u && u.HasData)
                {
                    return u;
                }
                if (_driver == DriverType.AgyCLI && _state.AgyAccumulatedUsage.HasData)
                {
                    return _state.AgyAccumulatedUsage;
                }
                return _state.OpenCodeAccumulatedUsage.HasData ? _state.OpenCodeAccumulatedUsage : null;
            }
        }
    }

    public StreamEventParser(DriverType driver)
    {
        _driver = driver;
    }

    public string AccumulatedThinkingText()
    {
        lock (_lock)
        {
            return _state.AccumulatedThinking.Trim();
        }
    }

    public StreamConsumeResult Consume(string line)
    {
        lock (_lock)
        {
            if (line.Length == 0 || line[0] != '{' || !TryParseObject(line, out var json))
            {
                if (_driver == DriverType.CustomCLI)
                {
                    var chunk = _state.AccumulatedText.Length == 0 ? line : "\n" + line;
                    _state.AccumulatedText += chunk;
                    return new StreamConsumeResult(chunk, null, null, false);
                }
                return new StreamConsumeResult(null, null, null, false);
            }

            // Capture session / conversation / thread ID, actual runtime model & exact token/cache telemetry
            CaptureSessionId(json);
            CaptureRuntimeModel(json);
            var usageUpdated = CaptureTokenUsage(json);

            StreamConsumeResult res;
            switch (_driver)
            {
                case DriverType.AgyCLI:
                    res = ConsumeAgyEvent(json);
                    break;
                case DriverType.CodexCLI:
                    res = ConsumeCodexEvent(json);
                    break;
                case DriverType.OpencodeCLI:
                    res = ConsumeOpenCodeEvent(json);
                    break;
                default:
                {
                    var (textDelta, activity) = ConsumeGenericEvent(json);
                    res = new StreamConsumeResult(textDelta, null, activity, false);
                    break;
                }
            }
            return new StreamConsumeResult(res.TextDelta, res.ThinkingDelta, res.Activity, usageUpdated);
        }
    }

    public string FinalAccumulatedText()
    {
        lock (_lock)
        {
            if (_driver == DriverType.OpencodeCLI)
            {
                var cleanFinal = _state.OpenCodeFinalStopText.Trim();
                if (cleanFinal.Length > 0)
                {
                    return cleanFinal;
                }
                var currentStep = _state.OpenCodeCurrentStepText.Trim();
                if (currentStep.Length > 0)
                {
                    return currentStep;
                }
            }
            return Text.Count(_state.LastFullMessage) > Text.Count(_state.AccumulatedText) ? _state.LastFullMessage : _state.AccumulatedText;
        }
    }

    // MARK: - 1. Antigravity CLI (`agy 1.5.26` --output-format stream-json)

    private StreamConsumeResult ConsumeAgyEvent(JsonElement json)
    {
        var agyEvent = (StreamJson.Str(json, "event") ?? "").Lowercased();

        if (agyEvent == "step_update" && StreamJson.Obj(json, "step_update") is { } step)
        {
            if (StreamJson.Str(step, "conversation_id") is { Length: > 0 } cid)
            {
                _state.CapturedSessionId = cid;
            }
            var stepType = (StreamJson.Str(step, "step_type") ?? "").Lowercased();
            var state = (StreamJson.Str(step, "state") ?? "").ToUpperInvariant();

            if (stepType == "thinking" || stepType == "thought" || stepType == "reasoning")
            {
                if ((StreamJson.Str(step, "thinking_delta") ?? StreamJson.Str(step, "thought_delta") ?? StreamJson.Str(step, "text_delta")) is { Length: > 0 } delta)
                {
                    _state.AccumulatedThinking += delta;
                    return new StreamConsumeResult(null, delta, null, false);
                }
                return new StreamConsumeResult(null, null, null, false);
            }

            if (stepType == "agent_response")
            {
                if ((StreamJson.Str(step, "thinking_delta") ?? StreamJson.Str(step, "thought_delta")) is { Length: > 0 } tDelta)
                {
                    _state.AccumulatedThinking += tDelta;
                    return new StreamConsumeResult(null, tDelta, null, false);
                }
                if (StreamJson.Str(step, "text_delta") is { Length: > 0 } delta)
                {
                    _state.AccumulatedText += delta;
                    return new StreamConsumeResult(delta, null, null, false);
                }
                return new StreamConsumeResult(null, null, null, false);
            }

            if (stepType == "tool")
            {
                var toolInfo = StreamJson.Obj(step, "tool_info");
                var toolName = StreamJson.Str(step, "tool_name")
                    ?? StreamJson.Str(toolInfo, "name")
                    ?? "工具";
                if (state == "ERROR" || state == "FAILED" || state == "DENIED")
                {
                    var errMsg = StreamJson.Str(step, "error") ?? StreamJson.Str(toolInfo, "error") ?? $"工具调用失败（{state}）";
                    _state.CapturedToolError = $"工具 {toolName} 执行失败：{errMsg}";
                    return new StreamConsumeResult(null, null, null, false);
                }
                if (state == "ACTIVE")
                {
                    var stepIdx = StreamJson.IntVal(StreamJson.Field(step, "step_index"), out var stepIndexValue)
                        ? stepIndexValue.ToString(System.Globalization.CultureInfo.InvariantCulture)
                        : "";
                    var dedupeKey = $"agy-tool-{stepIdx}-{toolName}";
                    if (_state.SeenActivityKeys.Contains(dedupeKey)) return new StreamConsumeResult(null, null, null, false);
                    _state.SeenActivityKeys.Add(dedupeKey);

                    if (StreamJson.Obj(toolInfo, "parameters") is { } parameters)
                    {
                        if ((StreamJson.Str(parameters, "CommandLine") ?? StreamJson.Str(parameters, "command")) is { Length: > 0 } cmd)
                        {
                            return new StreamConsumeResult(null, null, $"执行：{CompactCommand(cmd)}", false);
                        }
                        if ((StreamJson.Str(parameters, "Path") ?? StreamJson.Str(parameters, "TargetFile") ?? StreamJson.Str(parameters, "AbsolutePath")) is { Length: > 0 } path)
                        {
                            var baseName = Paths.FileName(path);
                            return new StreamConsumeResult(null, null, $"{FriendlyToolVerb(toolName)} {baseName}", false);
                        }
                    }
                    return new StreamConsumeResult(null, null, $"调用 {toolName}", false);
                }
            }

            return new StreamConsumeResult(null, null, null, false);
        }

        if (agyEvent == "result" && StreamJson.Obj(json, "result") is { } result)
        {
            if (StreamJson.Str(result, "conversation_id") is { Length: > 0 } cid)
            {
                _state.CapturedSessionId = cid;
            }

            var status = (StreamJson.Str(result, "status") ?? "").ToUpperInvariant();
            _state.ConfirmedCompletion = status is "SUCCESS" or "OK" or "COMPLETED";
            if (!_state.ConfirmedCompletion)
            {
                    _state.CapturedError = StreamJson.Str(result, "error")
                        ?? StreamJson.Str(StreamJson.Obj(result, "error"), "message")
                        ?? StreamJson.Str(result, "message")
                        ?? $"agy 未确认本轮成功（{(status.Length == 0 ? "状态未知" : status)}）。";
            }
            var response = StreamJson.Str(result, "response") ?? "";
            if (StreamJson.ObjArray(result, "denied_actions") is { Length: > 0 } denied
                && _state.AccumulatedText.Trim().Length == 0
                && response.Trim().Length == 0)
            {
                var names = string.Join("、", denied
                    .Select(item => StreamJson.Str(item, "display_name") ?? StreamJson.Str(item, "action"))
                    .Where(name => name is not null));
                _state.CapturedError = $"无头模式下权限被拒（{(names.Length == 0 ? "工具调用" : names)}），当前只读/受限模式不允许执行该操作。";
            }
            if (_state.AccumulatedText.Trim().Length == 0
                && response.Trim().Length > 0)
            {
                _state.AccumulatedText = response;
                return new StreamConsumeResult(response, null, null, false);
            }
            return new StreamConsumeResult(null, null, null, false);
        }

        if (agyEvent == "error")
        {
            _state.CapturedError = StreamJson.Str(json, "error") ?? StreamJson.Str(json, "message") ?? "agy 报告本轮失败。";
            return new StreamConsumeResult(null, null, null, false);
        }

        var (textDelta, activity) = ConsumeGenericEvent(json);
        return new StreamConsumeResult(textDelta, null, activity, false);
    }

    // MARK: - 2. Codex CLI (`codex-cli 0.174.0` exec --json)

    private StreamConsumeResult ConsumeCodexEvent(JsonElement json)
    {
        var eventType = (StreamJson.Str(json, "type") ?? "").Lowercased();

        if (eventType == "turn.completed")
        {
            _state.ConfirmedCompletion = true;
            return new StreamConsumeResult(null, null, null, false);
        }
        if (eventType == "error" || eventType == "turn.failed")
        {
            var errObj = StreamJson.Obj(json, "error");
            var msg = StreamJson.Str(json, "message")
                ?? StreamJson.Str(errObj, "message")
                ?? StreamJson.Str(json, "error");
            _state.CapturedError = msg ?? "Codex 报告本轮失败。";
            return new StreamConsumeResult(null, null, null, false);
        }

        if (StreamJson.Obj(json, "item") is not { } item)
        {
            return new StreamConsumeResult(null, null, null, false);
        }

        var itemType = (StreamJson.Str(item, "type") ?? "").Lowercased();
        var itemId = StreamJson.Str(item, "id") ?? "";

        if (itemType == "agent_message" || itemType == "message")
        {
            if (StreamJson.Str(item, "text") is { Length: > 0 } text)
            {
                return new StreamConsumeResult(ComputeDelta(text), null, null, false);
            }
            if (StreamJson.Field(item, "content") is { ValueKind: JsonValueKind.Array } contentArr)
            {
                var joined = string.Concat(contentArr.EnumerateArray()
                    .Select(block => StreamJson.Str(block, "text"))
                    .Where(text => text is not null));
                if (joined.Length > 0)
                {
                    return new StreamConsumeResult(ComputeDelta(joined), null, null, false);
                }
            }
            return new StreamConsumeResult(null, null, null, false);
        }

        // Deduplicate started/completed activity items by item.id
        var dedupeKey = itemId.Length == 0 ? $"codex-{itemType}-{eventType}" : $"codex-{itemId}";
        if (itemType == "command_execution")
        {
            var status = (StreamJson.Str(item, "status") ?? "").Lowercased();
            int? exitCode = StreamJson.IntVal(StreamJson.Field(item, "exit_code"), out var exitCodeValue) ? exitCodeValue : null;
            if (status == "failed" || (exitCode is { } code && code != 0))
            {
                var cmd = StreamJson.Str(item, "command") ?? "终端命令";
                var errOut = (StreamJson.Str(item, "aggregated_output") ?? "").Trim();
                _state.CapturedToolError = $"命令执行失败（{CompactCommand(cmd)}）：{(errOut.Length == 0 ? $"退出码 {exitCode ?? -1}" : Text.Prefix(errOut, 180))}";
            }
            if (eventType != "item.started" && _state.SeenActivityKeys.Contains(dedupeKey)) return new StreamConsumeResult(null, null, null, false);
            if (_state.SeenActivityKeys.Contains(dedupeKey)) return new StreamConsumeResult(null, null, null, false);
            _state.SeenActivityKeys.Add(dedupeKey);
            var command = StreamJson.Str(item, "command") ?? "终端命令";
            return new StreamConsumeResult(null, null, $"执行：{CompactCommand(command)}", false);
        }

        if (itemType == "file_change")
        {
            if (_state.SeenActivityKeys.Contains(dedupeKey)) return new StreamConsumeResult(null, null, null, false);
            _state.SeenActivityKeys.Add(dedupeKey);
            return new StreamConsumeResult(null, null, "更新了工作区文件", false);
        }

        if (itemType == "reasoning")
        {
            var key = itemId.Length == 0 ? $"codex-reasoning-{_state.SeenReasoningPartLengths.Count}" : $"codex-reasoning-{itemId}";
            if (StreamJson.Str(item, "text") is { Length: > 0 } text)
            {
                var delta = AppendReasoningChunk(key, text);
                return new StreamConsumeResult(null, delta, null, false);
            }
            return new StreamConsumeResult(null, null, null, false);
        }

        return new StreamConsumeResult(null, null, null, false);
    }

    // MARK: - 3. OpenCode CLI (`opencode 1.19.6` run --format json --thinking)

    private StreamConsumeResult ConsumeOpenCodeEvent(JsonElement json)
    {
        var eventType = (StreamJson.Str(json, "type") ?? "").Lowercased();

        if (eventType == "step_start")
        {
            _state.ConfirmedCompletion = false;
            _state.OpenCodeCurrentStepText = "";
            return new StreamConsumeResult(null, null, null, false);
        }

        if (eventType == "step_finish")
        {
            var part = StreamJson.Obj(json, "part");
            var reason = (StreamJson.Str(part, "reason") ?? "").Lowercased();
            var stepText = _state.OpenCodeCurrentStepText.Trim();
            if (reason == "stop")
            {
                _state.ConfirmedCompletion = true;
                if (stepText.Length > 0) { _state.OpenCodeFinalStopText = stepText; }
            }
            else if (reason is "length" or "error" or "content-filter" or "content_filter")
            {
                _state.CapturedError = $"OpenCode 提前结束本轮（{reason}），已保留收到的内容。";
            }
            // If reason == "tool-calls", any short English narration emitted before calling tools
            // stays out of `_openCodeFinalStopText` so the final bubble contains ONLY the clean final answer!
            _state.OpenCodeCurrentStepText = "";
            return new StreamConsumeResult(null, null, null, false);
        }

        if (eventType == "error")
        {
            _state.CapturedError = StreamJson.Str(json, "error") ?? StreamJson.Str(StreamJson.Obj(json, "error"), "message")
                ?? StreamJson.Str(json, "message") ?? "OpenCode 报告本轮失败。";
            return new StreamConsumeResult(null, null, null, false);
        }

        if (StreamJson.Obj(json, "part") is { } partObject)
        {
            var partType = (StreamJson.Str(partObject, "type") ?? eventType).Lowercased();
            if ((partType == "reasoning" || eventType == "reasoning")
                && StreamJson.Str(partObject, "text") is { Length: > 0 } reasoningText)
            {
                var partId = StreamJson.Str(partObject, "id") ?? $"oc-reasoning-{_state.SeenReasoningPartLengths.Count}";
                var delta = AppendReasoningChunk(partId, reasoningText);
                return new StreamConsumeResult(null, delta, null, false);
            }
            if (partType == "text" && StreamJson.Str(partObject, "text") is { Length: > 0 } text)
            {
                _state.OpenCodeCurrentStepText = text;
                // Only stream non-English-narration text live, or stream normally and let finalAccumulatedText replace with clean stop text
                var trimmed = text.Trim();
                var looksLikeEnglishToolNarration = Text.Count(trimmed) < 260
                    && (trimmed.HasPrefix("I'll ") || trimmed.HasPrefix("Let me ") || trimmed.HasPrefix("Now I'll ") || trimmed.HasPrefix("I have the full picture") || trimmed.HasPrefix("Skills reviewed"));
                if (looksLikeEnglishToolNarration)
                {
                    return new StreamConsumeResult(null, null, "正在检索工作区与技能…", false);
                }
                return new StreamConsumeResult(ComputeDelta(text), null, null, false);
            }
            if (partType == "tool" || eventType == "tool_use")
            {
                var toolName = StreamJson.Str(partObject, "tool") ?? StreamJson.Str(partObject, "name") ?? "工具";
                var state = StreamJson.Obj(partObject, "state");
                var status = (StreamJson.Str(state, "status") ?? "").Lowercased();
                if (status == "error"
                    && (StreamJson.Str(state, "error") ?? "").Trim() is { Length: > 0 } toolErr)
                {
                    _state.CapturedToolError = $"工具 {toolName} 执行失败：{toolErr}";
                    var errLower = toolErr.Lowercased();
                    if (errLower.Contains("rejected permission") || errLower.Contains("permission denied"))
                    {
                        _state.CapturedError = $"工具 {toolName} 被权限拦截：{toolErr}";
                    }
                }
                var title = (StreamJson.Str(state, "title") ?? "").Trim();
                string label;
                if (title.Length > 0)
                {
                    label = $"调用 {toolName} · {Text.Prefix(title, 36)}";
                }
                else
                {
                    label = $"调用 {toolName}";
                }
                return new StreamConsumeResult(null, null, label, false);
            }
        }

        if (StreamJson.Str(json, "text") is { Length: > 0 } plainText)
        {
            return new StreamConsumeResult(ComputeDelta(plainText), null, null, false);
        }

        return new StreamConsumeResult(null, null, null, false);
    }

    private string? AppendReasoningChunk(string partKey, string fullText)
    {
        var prevLen = _state.SeenReasoningPartLengths.GetValueOrDefault(partKey, 0);
        if (Text.Count(fullText) <= prevLen) return null;
        var suffix = Text.DropFirst(fullText, prevLen);
        _state.SeenReasoningPartLengths[partKey] = Text.Count(fullText);
        var prefix = prevLen == 0 && _state.AccumulatedThinking.Length > 0 && !_state.AccumulatedThinking.HasSuffix("\n")
            ? "\n" : "";
        var chunk = prefix + suffix;
        _state.AccumulatedThinking += chunk;
        return chunk;
    }

    // MARK: - Generic Fallback

    private (string? TextDelta, string? Activity) ConsumeGenericEvent(JsonElement json)
    {
        var eventType = (StreamJson.Str(json, "type") ?? "").Lowercased();

        if (StreamJson.Obj(json, "delta") is { } deltaObj && StreamJson.Str(deltaObj, "text") is { Length: > 0 } objectText)
        {
            _state.AccumulatedText += objectText;
            return (objectText, null);
        }
        if (StreamJson.Str(json, "delta") is { Length: > 0 } deltaStr)
        {
            _state.AccumulatedText += deltaStr;
            return (deltaStr, null);
        }

        if (eventType == "assistant" || eventType == "message" || eventType == "result" || eventType == "text")
        {
            if (StreamJson.Str(json, "result") is { Length: > 0 } resultStr)
            {
                return (ComputeDelta(resultStr), null);
            }
            if (StreamJson.Str(json, "text") is { Length: > 0 } text)
            {
                return (ComputeDelta(text), null);
            }
            if (StreamJson.Obj(json, "message") is { } msg)
            {
                if (StreamJson.Str(msg, "content") is { Length: > 0 } contentStr)
                {
                    return (ComputeDelta(contentStr), null);
                }
                if (StreamJson.Field(msg, "content") is { ValueKind: JsonValueKind.Array } blocks)
                {
                    var extractedText = "";
                    string? toolLabel = null;
                    foreach (var block in blocks.EnumerateArray())
                    {
                        var btype = (StreamJson.Str(block, "type") ?? "").Lowercased();
                        if (btype == "text" && StreamJson.Str(block, "text") is { } t)
                        {
                            extractedText += t;
                        }
                        else if (btype == "tool_use" && StreamJson.Str(block, "name") is { } n)
                        {
                            toolLabel = $"调用 {n}";
                        }
                    }
                    var d = extractedText.Length == 0 ? null : ComputeDelta(extractedText);
                    return (d, toolLabel);
                }
            }
        }

        return (null, null);
    }

    // MARK: - Helpers

    private void CaptureSessionId(JsonElement json)
    {
        foreach (var key in new[] { "conversation_id", "conversationId", "thread_id", "threadId", "session_id", "sessionID" })
        {
            if (StreamJson.Str(json, key) is { Length: > 0 } sid)
            {
                _state.CapturedSessionId = sid;
            }
        }
        if (StreamJson.Str(StreamJson.Obj(json, "part"), "sessionID") is { Length: > 0 } partSessionId)
        {
            _state.CapturedSessionId = partSessionId;
        }
        if (StreamJson.Str(StreamJson.Obj(json, "step_update"), "conversation_id") is { Length: > 0 } stepSessionId)
        {
            _state.CapturedSessionId = stepSessionId;
        }
        if (StreamJson.Str(StreamJson.Obj(json, "result"), "conversation_id") is { Length: > 0 } resultSessionId)
        {
            _state.CapturedSessionId = resultSessionId;
        }
    }

    private void CaptureRuntimeModel(JsonElement json)
    {
        foreach (var key in new[] { "model", "modelID", "model_id" })
        {
            if (StreamJson.Str(json, key) is { } m && m.Trim().Length > 0)
            {
                _state.CapturedModel = m.Trim();
            }
        }
        string[] nestedKeys = ["init", "result", "step_update", "part", "session", "turn", "item", "metadata"];
        foreach (var containerKey in nestedKeys)
        {
            if (StreamJson.Obj(json, containerKey) is { } obj)
            {
                foreach (var key in new[] { "model", "modelID", "model_id" })
                {
                    if (StreamJson.Str(obj, key) is { } m && m.Trim().Length > 0)
                    {
                        _state.CapturedModel = m.Trim();
                    }
                }
            }
        }
    }

    /// Extracts exact token & prompt-cache telemetry normalized across agy, codex, and opencode JSON streams.
    private bool CaptureTokenUsage(JsonElement json)
    {
        int IntVal(JsonElement? element, string key) => StreamJson.IntVal(StreamJson.Field(element, key), out var value) ? value : 0;

        switch (_driver)
        {
            case DriverType.AgyCLI:
            {
                if (StreamJson.Obj(StreamJson.Obj(json, "result"), "usage") is { } resultUsage)
                {
                    var inp = IntVal(resultUsage, "input_tokens");
                    var outTokens = IntVal(resultUsage, "output_tokens");
                    var think = IntVal(resultUsage, "thinking_tokens");
                    var cacheRead = IntVal(resultUsage, "cache_read_tokens");
                    var cacheWrite = IntVal(resultUsage, "cache_write_tokens");
                    var tot = IntVal(resultUsage, "total_tokens");
                    var snap = new TokenUsageSnapshot
                    {
                        InputTokens = Math.Max(inp, cacheRead),
                        OutputTokens = outTokens,
                        ThinkingTokens = think,
                        CacheReadTokens = cacheRead,
                        CacheWriteTokens = cacheWrite,
                        TotalTokens = tot > 0 ? tot : (inp + outTokens)
                    };
                    if (snap.HasData)
                    {
                        _state.CapturedUsage = snap;
                        return true;
                    }
                }
                else if ((StreamJson.Obj(StreamJson.Obj(json, "step_update"), "usage") ?? StreamJson.Obj(json, "usage")) is { } stepUsage)
                {
                    var inp = IntVal(stepUsage, "input_tokens");
                    var outTokens = IntVal(stepUsage, "output_tokens");
                    var think = IntVal(stepUsage, "thinking_tokens");
                    var cacheRead = IntVal(stepUsage, "cache_read_tokens");
                    var cacheWrite = IntVal(stepUsage, "cache_write_tokens");
                    var tot = IntVal(stepUsage, "total_tokens");
                    if (inp > 0 || outTokens > 0 || think > 0)
                    {
                        _state.AgyAccumulatedUsage.InputTokens += Math.Max(inp, cacheRead);
                        _state.AgyAccumulatedUsage.OutputTokens += outTokens;
                        _state.AgyAccumulatedUsage.ThinkingTokens += think;
                        _state.AgyAccumulatedUsage.CacheReadTokens += cacheRead;
                        _state.AgyAccumulatedUsage.CacheWriteTokens += cacheWrite;
                        _state.AgyAccumulatedUsage.TotalTokens += tot > 0 ? tot : (inp + outTokens);
                        return true;
                    }
                }
                return false;
            }

            case DriverType.CodexCLI:
            {
                var usageObj = StreamJson.Obj(json, "usage")
                    ?? StreamJson.Obj(StreamJson.Obj(json, "payload"), "usage")
                    ?? StreamJson.Obj(StreamJson.Obj(json, "turn"), "usage");
                if (usageObj is { } u)
                {
                    var inp = IntVal(u, "input_tokens");
                    var cached = IntVal(u, "cached_input_tokens") > 0 ? IntVal(u, "cached_input_tokens") : IntVal(u, "cache_read_tokens");
                    var outTokens = IntVal(u, "output_tokens");
                    var think = IntVal(u, "reasoning_output_tokens") > 0 ? IntVal(u, "reasoning_output_tokens") : IntVal(u, "thinking_tokens");
                    var tot = IntVal(u, "total_tokens");
                    var snap = new TokenUsageSnapshot
                    {
                        InputTokens = Math.Max(inp, cached),
                        OutputTokens = outTokens,
                        ThinkingTokens = think,
                        CacheReadTokens = cached,
                        CacheWriteTokens = 0,
                        TotalTokens = tot > 0 ? tot : (inp + outTokens)
                    };
                    if (snap.HasData)
                    {
                        _state.CapturedUsage = snap;
                        return true;
                    }
                }
                return false;
            }

            case DriverType.OpencodeCLI:
            {
                // OpenCode emits per-step token stats on `step_finish` (`part.tokens` + `part.cost`), where
                // `tokens.input` excludes `cache.read` & `cache.write`. Accumulate across all tool steps!
                var part = StreamJson.Obj(json, "part");
                if ((StreamJson.Obj(part, "tokens") ?? StreamJson.Obj(json, "tokens")) is { } tokensElement)
                {
                    var rawInput = IntVal(tokensElement, "input");
                    var outTokens = IntVal(tokensElement, "output");
                    var reasoning = IntVal(tokensElement, "reasoning");
                    var cacheObj = StreamJson.Obj(tokensElement, "cache");
                    var cacheRead = IntVal(cacheObj, "read");
                    var cacheWrite = IntVal(cacheObj, "write");
                    var normalizedInput = rawInput + cacheRead + cacheWrite;
                    var tot = IntVal(tokensElement, "total");
                    var stepTotal = tot > 0 ? tot : (normalizedInput + outTokens + reasoning);
                    double? stepCost = StreamJson.DoubleVal(StreamJson.Field(part, "cost"), out var partCost) ? partCost
                        : StreamJson.DoubleVal(StreamJson.Field(json, "cost"), out var topCost) ? topCost : null;

                    if (stepTotal > 0 || normalizedInput > 0 || outTokens > 0 || reasoning > 0)
                    {
                        _state.OpenCodeAccumulatedUsage.InputTokens += normalizedInput;
                        _state.OpenCodeAccumulatedUsage.OutputTokens += outTokens;
                        _state.OpenCodeAccumulatedUsage.ThinkingTokens += reasoning;
                        _state.OpenCodeAccumulatedUsage.CacheReadTokens += cacheRead;
                        _state.OpenCodeAccumulatedUsage.CacheWriteTokens += cacheWrite;
                        _state.OpenCodeAccumulatedUsage.TotalTokens += stepTotal;
                        if (stepCost is { } cost)
                        {
                            _state.OpenCodeAccumulatedUsage.CostUSD = (_state.OpenCodeAccumulatedUsage.CostUSD ?? 0) + cost;
                        }
                        return true;
                    }
                }
                return false;
            }

            default:
            {
                if (StreamJson.Obj(json, "usage") is { } u)
                {
                    var inp = IntVal(u, "input_tokens") > 0 ? IntVal(u, "input_tokens") : IntVal(u, "prompt_tokens");
                    var outTokens = IntVal(u, "output_tokens") > 0 ? IntVal(u, "output_tokens") : IntVal(u, "completion_tokens");
                    var cached = IntVal(u, "cache_read_tokens") > 0 ? IntVal(u, "cache_read_tokens") : IntVal(u, "cached_input_tokens");
                    var tot = IntVal(u, "total_tokens");
                    var snap = new TokenUsageSnapshot
                    {
                        InputTokens = Math.Max(inp, cached),
                        OutputTokens = outTokens,
                        ThinkingTokens = IntVal(u, "thinking_tokens"),
                        CacheReadTokens = cached,
                        CacheWriteTokens = 0,
                        TotalTokens = tot > 0 ? tot : (inp + outTokens)
                    };
                    if (snap.HasData)
                    {
                        _state.CapturedUsage = snap;
                        return true;
                    }
                }
                return false;
            }
        }
    }

    private string CompactCommand(string raw)
    {
        var cleaned = raw.Trim();
        foreach (var prefix in new[] { "/bin/zsh -lc ", "/bin/bash -lc ", "/bin/sh -c " })
        {
            if (cleaned.HasPrefix(prefix))
            {
                cleaned = Text.DropFirst(cleaned, Text.Count(prefix));
                if (cleaned.HasPrefix("'") && cleaned.HasSuffix("'") && Text.Count(cleaned) >= 2)
                {
                    var stripped = Text.DropFirst(cleaned, 1);
                    cleaned = Text.Prefix(stripped, Text.Count(stripped) - 1);
                }
                break;
            }
        }
        cleaned = cleaned.Replace("\n", " ");
        return Text.Prefix(cleaned, 46);
    }

    private string FriendlyToolVerb(string toolName)
    {
        var lower = toolName.Lowercased();
        if (lower.Contains("read") || lower.Contains("view")) return "读取";
        if (lower.Contains("write") || lower.Contains("edit") || lower.Contains("replace")) return "编辑";
        if (lower.Contains("grep") || lower.Contains("find") || lower.Contains("search")) return "搜索";
        return $"调用 {toolName}";
    }

    private string? ComputeDelta(string newText)
    {
        if (newText.HasPrefix(_state.LastFullMessage) && _state.LastFullMessage.Length > 0)
        {
            var delta = Text.DropFirst(newText, Text.Count(_state.LastFullMessage));
            _state.LastFullMessage = newText;
            _state.AccumulatedText += delta;
            return delta.Length == 0 ? null : delta;
        }
        if (newText == _state.LastFullMessage)
        {
            return null;
        }
        if (_state.AccumulatedText.Length == 0)
        {
            _state.LastFullMessage = newText;
            _state.AccumulatedText = newText;
            return newText;
        }
        var sep = _state.AccumulatedText.HasSuffix("\n") ? "\n" : "\n\n";
        _state.LastFullMessage = newText;
        _state.AccumulatedText += sep + newText;
        return sep + newText;
    }

    private static bool TryParseObject(string line, out JsonElement json)
    {
        json = default;
        try
        {
            using var document = JsonDocument.Parse(line);
            if (document.RootElement.ValueKind != JsonValueKind.Object) return false;
            json = document.RootElement.Clone();
            return true;
        }
        catch (JsonException)
        {
            return false;
        }
    }
}
