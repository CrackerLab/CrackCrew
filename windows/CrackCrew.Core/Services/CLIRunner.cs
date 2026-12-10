using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace CrackCrew.Core;

/// Telemetry tuple of <see cref="ActiveRunHandle.TelemetrySnapshot"/> —
/// Swift's `(elapsedSeconds:idleSeconds:activities:outputTail:stderrTail:)`.
public readonly record struct RunTelemetry(int ElapsedSeconds, int IdleSeconds, IReadOnlyList<string> Activities, string OutputTail, string StderrTail);

/// <summary>
/// Live handle for an active CLI or API run, exposing kill control and rolling telemetry for Watchdog.
/// </summary>
public sealed class ActiveRunHandle
{
    public string AgentId { get; }
    public Guid RoomId { get; }
    public DateTimeOffset StartedAt { get; } = Dates.Now;

    private sealed class State
    {
        public ChildProcess? Process;
        public Action? CancelNetwork;
        public bool IsCancelled;
        public bool KilledByWatchdog;
        public long LastProgressAt = Stopwatch.GetTimestamp();
        public ulong ProgressGeneration;
        public List<string> RecentActivities = [];
        public string OutputTail = "";
        public string StderrTail = "";

        public void MarkProgress()
        {
            LastProgressAt = Stopwatch.GetTimestamp();
            ProgressGeneration++;
        }
    }

    private readonly long _startedInstant = Stopwatch.GetTimestamp();
    private readonly object _gate = new();
    private readonly State _state = new();

    public ActiveRunHandle(string agentId, Guid roomId)
    {
        AgentId = agentId;
        RoomId = roomId;
    }

    public void Attach(ChildProcess process)
    {
        bool cancelled;
        lock (_gate)
        {
            _state.Process = process;
            cancelled = _state.IsCancelled;
        }
        if (cancelled) { TerminateProcess(process); }
    }

    public void AttachNetwork(Action cancel)
    {
        bool cancelled;
        lock (_gate)
        {
            _state.CancelNetwork = cancel;
            cancelled = _state.IsCancelled;
        }
        if (cancelled) { cancel(); }
    }

    public void DetachNetwork()
    {
        lock (_gate) { _state.CancelNetwork = null; }
    }

    public void RecordActivity(string text)
    {
        lock (_gate)
        {
            _state.MarkProgress();
            _state.RecentActivities.Add(text);
            if (_state.RecentActivities.Count > 40)
            {
                _state.RecentActivities.RemoveRange(0, _state.RecentActivities.Count - 40);
            }
        }
    }

    public void AppendOutput(string chunk)
    {
        lock (_gate)
        {
            _state.MarkProgress();
            _state.OutputTail += chunk;
            if (Text.Count(_state.OutputTail) > 4000)
            {
                _state.OutputTail = Text.Suffix(_state.OutputTail, 4000);
            }
        }
    }

    public void AppendStderr(string chunk)
    {
        lock (_gate)
        {
            _state.StderrTail += chunk;
            if (Text.Count(_state.StderrTail) > 2000)
            {
                _state.StderrTail = Text.Suffix(_state.StderrTail, 2000);
            }
        }
    }

    public void RecordProgress()
    {
        lock (_gate) { _state.MarkProgress(); }
    }

    public ulong ProgressVersion { get { lock (_gate) return _state.ProgressGeneration; } }

    public bool IsCancelled { get { lock (_gate) return _state.IsCancelled; } }

    public bool KilledByWatchdog { get { lock (_gate) return _state.KilledByWatchdog; } }

    public void Cancel(bool byWatchdog = false)
    {
        Cancel(expectedProgress: null, byWatchdog);
    }

    public bool CancelIfNoProgress(ulong since, bool byWatchdog)
    {
        return Cancel(since, byWatchdog);
    }

    private bool Cancel(ulong? expectedProgress, bool byWatchdog)
    {
        ChildProcess? process;
        Action? stopNetwork;
        lock (_gate)
        {
            if (_state.IsCancelled || (expectedProgress is { } expected && expected != _state.ProgressGeneration))
            {
                return false;
            }
            _state.IsCancelled = true;
            _state.KilledByWatchdog = byWatchdog;
            process = _state.Process;
            stopNetwork = _state.CancelNetwork;
        }
        stopNetwork?.Invoke();
        if (process is not null) { TerminateProcess(process); }
        return true;
    }

    public RunTelemetry TelemetrySnapshot()
    {
        lock (_gate)
        {
            var now = Stopwatch.GetTimestamp();
            return new RunTelemetry(
                SecondsSince(_startedInstant, now),
                SecondsSince(_state.LastProgressAt, now),
                _state.RecentActivities.ToArray(),
                _state.OutputTail,
                _state.StderrTail);
        }
    }

    private static int SecondsSince(long fromTicks, long toTicks) =>
        (int)((toTicks - fromTicks) / Stopwatch.Frequency);

    private static void TerminateProcess(ChildProcess process)
    {
        // WIN: Windows has no SIGTERM for pipe-attached console children — the SIGTERM step and the
        // delayed SIGKILL escalation both resolve to Subprocess.Signal, which ends the job-object tree.
        Subprocess.Signal(process);
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(1.2)).ConfigureAwait(false);
                Subprocess.Signal(process);
            }
            catch
            {
                // A disposed handle only means the run already ended.
            }
        });
    }
}

/// <summary>Executes agy, codex, opencode, custom CLI, and OpenAI-compatible API calls with live streaming.</summary>
public sealed class CLIRunner : AgentTurnRunning
{
    public static readonly CLIRunner Shared = new();

    /// <summary>
    /// Shared client for the OpenAI streaming driver. The infinite timeout mirrors URLSession, whose
    /// request timeout covers only the header exchange — the SSE body streams until cancelled.
    /// </summary>
    private static readonly HttpClient ApiHttpClient = new() { Timeout = Timeout.InfiniteTimeSpan };

    public CLIRunner() { }

    public async Task<RunnerResult> Run(
        AgentConfig agent,
        string prompt,
        string workingDirectory,
        string? sessionId,
        bool readOnly = false,
        ExecutionPermissionMode permissionMode = ExecutionPermissionMode.Auto,
        ActiveRunHandle? handle = null,
        Action<string>? onStreamDelta = null,
        Action<string>? onActivity = null,
        Action<string>? onThinkingDelta = null,
        Action<TokenUsageSnapshot>? onUsageUpdate = null)
    {
        ArgumentNullException.ThrowIfNull(handle);
        onStreamDelta ??= static _ => { };
        onActivity ??= static _ => { };
        onThinkingDelta ??= static _ => { };
        onUsageUpdate ??= static _ => { };

        // WIN: Swift also checks `Task.isCancelled` here through withTaskCancellationHandler; the port
        // expresses external-task cancellation by callers invoking handle.Cancel(), so only the handle
        // flag is observable at entry.
        if (handle.IsCancelled)
        {
            return new RunnerResult
            {
                FinalText = "",
                SessionId = sessionId,
                Activities = [],
                ErrorKind = RunnerErrorKind.Cancelled,
                ErrorMessage = "已停止",
                DurationSeconds = 0
            };
        }

        switch (agent.Driver)
        {
            case DriverType.OpenAIAPI:
            {
                var cancellation = new CancellationTokenSource();
                var task = Task.Run(() => RunOpenAIAPI(agent, prompt, handle,
                    onStreamDelta, onActivity, onThinkingDelta, onUsageUpdate, cancellation.Token));
                handle.AttachNetwork(() =>
                {
                    try { cancellation.Cancel(); }
                    catch (ObjectDisposedException) { }
                });
                try
                {
                    return await task.ConfigureAwait(false);
                }
                finally
                {
                    handle.DetachNetwork();
                    cancellation.Dispose();
                }
            }
            default:
                return await RunLocalCLI(
                    agent,
                    prompt,
                    workingDirectory,
                    sessionId,
                    readOnly,
                    permissionMode,
                    handle,
                    onStreamDelta,
                    onActivity,
                    onThinkingDelta,
                    onUsageUpdate).ConfigureAwait(false);
        }
    }

    // MARK: - Local CLI Driver (QuotaView-native: preserves real CLI home & hooks)

    private async Task<RunnerResult> RunLocalCLI(
        AgentConfig agent,
        string prompt,
        string workingDirectory,
        string? sessionId,
        bool readOnly,
        ExecutionPermissionMode permissionMode,
        ActiveRunHandle handle,
        Action<string> onStreamDelta,
        Action<string> onActivity,
        Action<string> onThinkingDelta,
        Action<TokenUsageSnapshot> onUsageUpdate)
    {
        var start = Dates.Now;
        var canonicalWorkingDir = Paths.RealPath(workingDirectory);
        var effectiveMode = readOnly ? ExecutionPermissionMode.Safe : permissionMode;

        string executablePath;
        List<string> arguments;
        byte[]? stdinPrompt = null;
        string? codexLastMsgFile = null;
        var trimmedModel = agent.ModelId.Trim();
        var trimmedEffort = (agent.ReasoningEffort ?? "").Trim();

        switch (agent.Driver)
        {
            case DriverType.AgyCLI:
            {
                if (EnvironmentResolver.Shared.ResolveBinary(DriverType.AgyCLI, agent.BinaryPath) is not { } bin)
                {
                    return MissingBinaryResult("未找到本机 agy CLI，请先安装或检查路径。", start);
                }
                executablePath = bin;
                arguments = effectiveMode switch
                {
                    ExecutionPermissionMode.Safe =>
                        ["--output-format", "stream-json", "--mode", "plan", "--sandbox"],
                    // Workspace sandboxed auto execution (terminal restrictions active via --sandbox)
                    ExecutionPermissionMode.Auto =>
                        ["--output-format", "stream-json", "--mode", "accept-edits", "--sandbox", "--dangerously-skip-permissions"],
                    // Full unsandboxed execution
                    _ =>
                        ["--output-format", "stream-json", "--mode", "accept-edits", "--dangerously-skip-permissions"]
                };
                if (trimmedModel.Length > 0)
                {
                    arguments.AddRange(["--model", trimmedModel]);
                }
                if (trimmedEffort.Length > 0)
                {
                    arguments.AddRange(["--effort", trimmedEffort]);
                }
                if (!string.IsNullOrEmpty(sessionId))
                {
                    arguments.AddRange(["--resume", sessionId]);
                }
                var promptBytes = System.Text.Encoding.UTF8.GetBytes(prompt);
                if (promptBytes.Length > 64 * 1024 || Array.IndexOf(promptBytes, (byte)0) >= 0)
                {
                    // Antigravity's documented headless stream accepts one user message per stdin line.
                    string line;
                    try
                    {
                        line = CrewJson.Encode(new AgyStdinMessage("user", new AgyStdinBody(prompt))) + "\n";
                    }
                    catch
                    {
                        return MissingBinaryResult("无法编码发送给 agy 的长消息。", start);
                    }
                    arguments.AddRange(["--input-format", "stream-json"]);
                    stdinPrompt = System.Text.Encoding.UTF8.GetBytes(line);
                }
                else
                {
                    arguments.Add("-p=" + prompt);
                }
                break;
            }

            case DriverType.CodexCLI:
            {
                if (EnvironmentResolver.Shared.ResolveBinary(DriverType.CodexCLI, agent.BinaryPath) is not { } bin)
                {
                    return MissingBinaryResult("未找到本机 codex CLI，请先安装或检查路径。", start);
                }
                executablePath = bin;
                var tmpFile = Path.Combine(Path.GetTempPath(), $"gc-codex-{Guid.NewGuid().ToString("D").ToUpperInvariant()}.txt");
                codexLastMsgFile = tmpFile;

                var sandboxMode = effectiveMode switch
                {
                    ExecutionPermissionMode.Safe => "read-only",
                    ExecutionPermissionMode.Auto => "workspace-write",
                    _ => "danger-full-access"
                };

                if (!string.IsNullOrEmpty(sessionId))
                {
                    arguments = ["--search", "exec", "resume", "--json"];
                    if (effectiveMode == ExecutionPermissionMode.Turbo)
                    {
                        arguments.Add("--dangerously-bypass-approvals-and-sandbox");
                    }
                    else
                    {
                        arguments.AddRange(["-c", "approval_policy=\"never\"", "-c", $"sandbox_mode=\"{sandboxMode}\""]);
                    }
                    if (trimmedEffort.Length > 0)
                    {
                        arguments.AddRange(["-c", $"model_reasoning_effort=\"{trimmedEffort}\""]);
                    }
                    arguments.AddRange(["--skip-git-repo-check", "--trust", "-o", tmpFile]);
                    if (trimmedModel.Length > 0)
                    {
                        arguments.AddRange(["-m", trimmedModel]);
                    }
                    arguments.AddRange([sessionId, "-"]);
                    stdinPrompt = System.Text.Encoding.UTF8.GetBytes(prompt);
                }
                else
                {
                    arguments = ["--search", "exec", "--json", "-C", canonicalWorkingDir];
                    if (effectiveMode == ExecutionPermissionMode.Turbo)
                    {
                        arguments.Add("--dangerously-bypass-approvals-and-sandbox");
                    }
                    else
                    {
                        arguments.AddRange(["-s", sandboxMode, "-c", "approval_policy=\"never\""]);
                    }
                    if (trimmedEffort.Length > 0)
                    {
                        arguments.AddRange(["-c", $"model_reasoning_effort=\"{trimmedEffort}\""]);
                    }
                    arguments.AddRange(["--skip-git-repo-check", "--trust", "--color", "never", "-o", tmpFile]);
                    if (trimmedModel.Length > 0)
                    {
                        arguments.AddRange(["-m", trimmedModel]);
                    }
                    arguments.Add("-");
                    stdinPrompt = System.Text.Encoding.UTF8.GetBytes(prompt);
                }
                break;
            }

            case DriverType.OpencodeCLI:
            {
                if (EnvironmentResolver.Shared.ResolveBinary(DriverType.OpencodeCLI, agent.BinaryPath) is not { } bin)
                {
                    return MissingBinaryResult("未找到本机 opencode CLI，请先安装或检查路径。", start);
                }
                executablePath = bin;
                // Verified against opencode 1.19.6:
                // --pure skips per-folder `.opencode/node_modules` & `.gitignore` bootstrap (10x faster & safe in read-only sandbox)
                // --thinking streams reasoning parts; --dir pins instance root to canonicalWorkingDir
                arguments = ["run", "--format", "json", "--thinking", "--dir", canonicalWorkingDir];
                if (trimmedModel.Length > 0)
                {
                    arguments.AddRange(["--model", trimmedModel]);
                }
                if (trimmedEffort.Length > 0)
                {
                    arguments.AddRange(["--variant", trimmedEffort]);
                }
                if (!string.IsNullOrEmpty(sessionId))
                {
                    arguments.AddRange(["--session", sessionId]);
                }
                // OpenCode combines positional arguments with stdin. Supply a single source for the prompt.
                stdinPrompt = System.Text.Encoding.UTF8.GetBytes(prompt);
                break;
            }

            case DriverType.CustomCLI:
            {
                // WIN: the custom-CLI host shell is PowerShell instead of `/bin/zsh -c`; the
                // {{prompt}} single-quote escaping is unchanged.
                executablePath = "powershell.exe";
                var template = agent.CustomCommandTemplate.Trim();
                if (template.Length == 0)
                {
                    return MissingBinaryResult("自定义 CLI 命令模板为空，请在成员设置中填写。", start);
                }
                if (Array.IndexOf(System.Text.Encoding.UTF8.GetBytes(prompt), (byte)0) >= 0)
                {
                    return MissingBinaryResult("自定义 CLI 无法通过命令参数接收包含 NUL 的消息。请改用支持标准输入的成员。", start);
                }
                var escaped = prompt.Replace("'", "'\\''");
                var cmd = template.Replace("{{prompt}}", "'" + escaped + "'");
                // Use non-login -c so user ~/.zprofile `cd` statements never hijack canonicalWorkingDir
                arguments = ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", cmd];
                break;
            }

            default:
                return MissingBinaryResult("内部驱动路由错误。", start);
        }

        try
        {
            // The Swift `var environment` copies the value-type dictionary out of the resolver; C#
            // dictionaries are reference types, so copy explicitly before mutating the copy below.
            var environment = new Dictionary<string, string>(
                EnvironmentResolver.Shared.ResolvedEnvironment(), StringComparer.OrdinalIgnoreCase);
            var launchArguments = new List<string>(arguments);
            SandboxPlan? sandbox = null;
            if (agent.Driver == DriverType.OpencodeCLI)
            {
                if (effectiveMode == ExecutionPermissionMode.Safe
                    || !string.Equals(environment.GetValueOrDefault("CRACKCREW_OPENCODE_PLUGINS"), "1", StringComparison.Ordinal))
                {
                    launchArguments.Insert(1, "--pure");
                }
                if (OpenCodePermissionEnvironmentValue(effectiveMode, workingDirectory, environment.GetValueOrDefault("OPENCODE_PERMISSION")) is { } permissionJson)
                {
                    environment["OPENCODE_PERMISSION"] = permissionJson;
                }
            }
            if (effectiveMode != ExecutionPermissionMode.Turbo && agent.Driver is DriverType.OpencodeCLI or DriverType.CustomCLI)
            {
                // WIN: the seatbelt launch (`sandbox-exec -p profile executable args`) becomes a
                // SandboxPlan handed to Subprocess.Run; the executable and the argument vector stay
                // unchanged (the macOS build swapped in WorkspaceSandbox.executable and prefixed `-p`).
                sandbox = WorkspaceSandbox.Plan(effectiveMode, canonicalWorkingDir, agent.Driver, environment);
                if (sandbox is null)
                {
                    return MissingBinaryResult("这个成员无法启用当前权限档位。请检查系统沙盒是否可用。", start);
                }
            }

            var parser = new StreamEventParser(agent.Driver);
            var capturedActivities = new List<ToolActivity>();
            var rawStderr = new RawTail(64 * 1024);
            var stdoutLineBuffer = new LineBuffer();
            void Consume(string line)
            {
                var parsed = parser.Consume(line);
                if (parsed.ThinkingDelta is { Length: > 0 } thinking)
                {
                    handle.RecordProgress();
                    onThinkingDelta(thinking);
                }
                if (parsed.TextDelta is { Length: > 0 } delta)
                {
                    handle.AppendOutput(delta);
                    onStreamDelta(delta);
                }
                if (parsed.Activity is { Length: > 0 } activity)
                {
                    handle.RecordActivity(activity);
                    capturedActivities.Add(new ToolActivity { Label = activity });
                    onActivity(activity);
                }
                if (parsed.UsageUpdated && parser.CapturedUsage is { } snap)
                {
                    handle.RecordProgress();
                    onUsageUpdate(snap);
                }
            }

            Subprocess.Result execution;
            try
            {
                if (handle.IsCancelled)
                {
                    return new RunnerResult
                    {
                        FinalText = "",
                        SessionId = sessionId,
                        Activities = [],
                        ErrorKind = RunnerErrorKind.Cancelled,
                        ErrorMessage = "已停止",
                        DurationSeconds = Dates.Since(Dates.Now, start)
                    };
                }
                execution = await Subprocess.Run(
                    executablePath, launchArguments,
                    stdout: data =>
                    {
                        stdoutLineBuffer.Append(data);
                        foreach (var line in stdoutLineBuffer.DrainLines()) Consume(line);
                    },
                    stderr: data =>
                    {
                        rawStderr.Append(data);
                        handle.AppendStderr(data.LenientUtf8());
                    },
                    directory: canonicalWorkingDir,
                    environment: environment,
                    input: stdinPrompt,
                    onLaunch: handle.Attach,
                    sandbox: sandbox).ConfigureAwait(false);
                if (!stdoutLineBuffer.IsEmpty)
                {
                    Consume(stdoutLineBuffer.Remainder());
                }
            }
            catch (Exception error)
            {
                var failure = Subprocess.IsArgumentTooLong(error)
                    ? "这条消息超出当前 CLI 的命令参数长度。请改用支持长消息的成员，或将长正文作为附件。"
                    : $"启动或读取 CLI 失败：{error.Message}";
                return new RunnerResult
                {
                    FinalText = parser.FinalAccumulatedText(),
                    SessionId = parser.CapturedSessionId ?? sessionId,
                    Activities = new ValueList<ToolActivity>(capturedActivities),
                    ErrorKind = RunnerErrorKind.Generic,
                    ErrorMessage = failure,
                    DurationSeconds = Dates.Since(Dates.Now, start),
                    Usage = parser.CapturedUsage,
                    ThinkingText = parser.AccumulatedThinkingText()
                };
            }

            var finalText = parser.FinalAccumulatedText();
            if (codexLastMsgFile is not null)
            {
                try
                {
                    var saved = File.ReadAllText(codexLastMsgFile).Trim();
                    if (saved.Length > 0)
                    {
                        finalText = saved;
                    }
                }
                catch
                {
                    // Swift `try? String(contentsOf:)` — a missing or unreadable file keeps the parsed text.
                }
            }

            var elapsed = Dates.Since(Dates.Now, start);
            var exitCode = execution.Status;
            string? resolvedModelId;
            {
                var captured = parser.CapturedModel;
                if (captured is not null && captured.Length > 0)
                {
                    resolvedModelId = captured;
                }
                else if (trimmedModel.Length > 0)
                {
                    resolvedModelId = trimmedModel;
                }
                else
                {
                    var eff = ModelCatalogService.Shared.EffectiveModelId(agent).modelId;
                    resolvedModelId = eff.Length == 0 ? null : eff;
                }
            }
            string? resolvedEffort;
            {
                if (trimmedEffort.Length > 0)
                {
                    resolvedEffort = trimmedEffort;
                }
                else
                {
                    var eff = ModelCatalogService.Shared.EffectiveReasoningEffort(agent).level;
                    resolvedEffort = eff.Length == 0 ? null : eff;
                }
            }

            var capturedUsage = parser.CapturedUsage;
            var capturedThinking = parser.AccumulatedThinkingText();

            if (handle.IsCancelled)
            {
                return new RunnerResult
                {
                    FinalText = finalText,
                    SessionId = parser.CapturedSessionId ?? sessionId,
                    Activities = new ValueList<ToolActivity>(capturedActivities),
                    ErrorKind = RunnerErrorKind.Cancelled,
                    ErrorMessage = handle.KilledByWatchdog ? "已被定时监工切断" : "已手动停止",
                    DurationSeconds = elapsed,
                    ResolvedModel = resolvedModelId,
                    ResolvedReasoningEffort = resolvedEffort,
                    Usage = capturedUsage,
                    ThinkingText = capturedThinking
                };
            }

            var trimmedFinal = finalText.Trim();
            var terminalMissing = agent.Driver != DriverType.CustomCLI && !parser.ConfirmedCompletion;
            var parserErr = parser.CapturedError
                ?? ((trimmedFinal.Length == 0 || terminalMissing) ? parser.CapturedToolError : null)
                ?? (terminalMissing ? "CLI 未返回本轮完成事件，已保留收到的内容。" : null);

            // WIN: `execution.outputTruncated` cannot be trusted yet — Subprocess keeps the parent's
            // own duplicates of the child's stdout/stderr write handles open until its pipe set is
            // disposed (after the drain window), so the output pumps never see EOF and the flag is
            // raised for every clean run. Treat a finished run as clean until Infrastructure closes
            // those duplicates right after launching the child; then restore `execution.OutputTruncated`
            // in the condition below (see "Needs elsewhere" in the port notes).
            var outputTruncated = false;
            if (exitCode != 0 || parserErr is not null || outputTruncated)
            {
                var pieces = new List<string>();
                if (parserErr is { } parserError && parserError.Length > 0) pieces.Add(parserError);
                if (outputTruncated) pieces.Add("子进程结束后输出流未正常关闭");
                var stderrText = rawStderr.Text().Trim();
                if (stderrText.Length > 0) pieces.Add(stderrText);
                var combinedErr = string.Join("\n", pieces);
                var kind = ClassifyError(combinedErr);
                return new RunnerResult
                {
                    FinalText = trimmedFinal,
                    SessionId = parser.CapturedSessionId ?? sessionId,
                    Activities = new ValueList<ToolActivity>(capturedActivities),
                    ErrorKind = kind,
                    ErrorMessage = HumanReadableError(kind, combinedErr, exitCode,
                        driver: exitCode != 0 ? agent.Driver : null),
                    DurationSeconds = elapsed,
                    ResolvedModel = resolvedModelId,
                    ResolvedReasoningEffort = resolvedEffort,
                    Usage = capturedUsage,
                    ThinkingText = capturedThinking
                };
            }

            return new RunnerResult
            {
                FinalText = trimmedFinal,
                SessionId = parser.CapturedSessionId ?? sessionId,
                Activities = new ValueList<ToolActivity>(capturedActivities),
                ErrorKind = RunnerErrorKind.None,
                ErrorMessage = null,
                DurationSeconds = elapsed,
                ResolvedModel = resolvedModelId,
                ResolvedReasoningEffort = resolvedEffort,
                Usage = capturedUsage,
                ThinkingText = capturedThinking
            };
        }
        finally
        {
            if (codexLastMsgFile is not null)
            {
                try { File.Delete(codexLastMsgFile); } catch { }
            }
        }
    }

    // MARK: - OpenAI-Compatible Streaming API Driver

    private async Task<RunnerResult> RunOpenAIAPI(
        AgentConfig agent,
        string prompt,
        ActiveRunHandle handle,
        Action<string> onStreamDelta,
        Action<string> onActivity,
        Action<string> onThinkingDelta,
        Action<TokenUsageSnapshot> onUsageUpdate,
        CancellationToken networkToken)
    {
        var start = Dates.Now;
        var base_ = agent.ApiBaseURL.Trim();
        if (base_.Length == 0) { base_ = "https://api.openai.com/v1"; }
        while (base_.HasSuffix("/")) { base_ = base_[..^1]; }
        var endpoint = base_.HasSuffix("/chat/completions") ? base_ : $"{base_}/chat/completions";

        if (!Uri.TryCreate(endpoint, UriKind.Absolute, out var url)
            || (url.Scheme != "http" && url.Scheme != "https")
            || url.Host.Length == 0)
        {
            return MissingBinaryResult($"API Base URL 无效：{endpoint}", start);
        }
        if (agent.ApiKey.Trim().Length == 0)
        {
            return MissingBinaryResult($"请先在成员设置中填写 {agent.Name} 的 API Key。", start);
        }

        var requestedModel = agent.ModelId.Length == 0 ? "gpt-4o-mini" : agent.ModelId;
        string payload;
        try
        {
            payload = CrewJson.Encode(new OpenAiChatRequest(
                requestedModel,
                true,
                new OpenAiStreamOptions(true),
                [
                    new OpenAiChatMessage("system", $"你是 CrackCrew 协作群中的成员 {agent.Name}（@{agent.Handle}）。请用简洁自然的中文回答；只有在明确需要其他同事接手时，才在回复最后一行写 [[NEXT: @handle | 任务说明]]。"),
                    new OpenAiChatMessage("user", prompt)
                ]));
        }
        catch (Exception)
        {
            return MissingBinaryResult("构建 API 请求失败。", start);
        }
        onActivity("正在连接 API...");

        var accumulated = "";
        var accumulatedThinking = "";
        string? reportedModel = null;
        TokenUsageSnapshot? apiUsage = null;
        var finished = false;
        var receivedCompletionEvent = false;
        string? terminalIssue = null;
        try
        {
            using var request = new HttpRequestMessage(HttpMethod.Post, url);
            request.Content = new ByteArrayContent(System.Text.Encoding.UTF8.GetBytes(payload));
            request.Content.Headers.TryAddWithoutValidation("Content-Type", "application/json");
            request.Headers.TryAddWithoutValidation("Authorization", $"Bearer {agent.ApiKey.Trim()}");

            using var response = await ApiHttpClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, networkToken).ConfigureAwait(false);
            var statusCode = (int)response.StatusCode;
            if (statusCode is < 200 or > 299)
            {
                var errBody = "";
                using (var errorReader = new StreamReader(
                    await response.Content.ReadAsStreamAsync(networkToken).ConfigureAwait(false), System.Text.Encoding.UTF8))
                {
                    while (await errorReader.ReadLineAsync(networkToken).ConfigureAwait(false) is { } line)
                    {
                        errBody += line;
                        if (System.Text.Encoding.UTF8.GetByteCount(errBody) >= 4096) break;
                    }
                }
                var kind = statusCode == 429 ? RunnerErrorKind.RateLimited
                    : statusCode == 401 || statusCode == 403 ? RunnerErrorKind.AuthExpired
                    : RunnerErrorKind.Generic;
                return new RunnerResult
                {
                    FinalText = "",
                    SessionId = null,
                    Activities = [new ToolActivity { Label = $"HTTP {statusCode}" }],
                    ErrorKind = kind,
                    ErrorMessage = HumanReadableError(kind, errBody, statusCode),
                    DurationSeconds = Dates.Since(Dates.Now, start),
                    ResolvedModel = requestedModel
                };
            }

            using var reader = new StreamReader(
                await response.Content.ReadAsStreamAsync(networkToken).ConfigureAwait(false), System.Text.Encoding.UTF8);
            while (await reader.ReadLineAsync(networkToken).ConfigureAwait(false) is { } line)
            {
                if (handle.IsCancelled)
                {
                    return new RunnerResult
                    {
                        FinalText = accumulated,
                        SessionId = null,
                        Activities = [],
                        ErrorKind = RunnerErrorKind.Cancelled,
                        ErrorMessage = "已停止",
                        DurationSeconds = Dates.Since(Dates.Now, start),
                        ResolvedModel = reportedModel ?? requestedModel,
                        Usage = apiUsage,
                        ThinkingText = accumulatedThinking.Trim()
                    };
                }
                if (!line.HasPrefix("data:")) continue;
                var payloadStr = Text.DropFirst(line, 5).Trim();
                if (payloadStr == "[DONE]")
                {
                    finished = receivedCompletionEvent;
                    break;
                }
                if (!TryParseJson(payloadStr, out var json)) continue;
                if (StreamJson.Field(json, "error") is { } error)
                {
                    var message = StreamJson.Str(StreamJson.Obj(json, "error"), "message") ?? StreamJson.Describe(error);
                    var kind = ClassifyError(message);
                    return new RunnerResult
                    {
                        FinalText = accumulated,
                        SessionId = null,
                        Activities = [],
                        ErrorKind = kind,
                        ErrorMessage = HumanReadableError(kind, message, 0),
                        DurationSeconds = Dates.Since(Dates.Now, start),
                        ResolvedModel = reportedModel ?? requestedModel,
                        Usage = apiUsage,
                        ThinkingText = accumulatedThinking.Trim()
                    };
                }
                if (StreamJson.Field(json, "choices") is { ValueKind: JsonValueKind.Array } choices
                    && choices.GetArrayLength() > 0
                    && choices[0].ValueKind == JsonValueKind.Object)
                {
                    var choice = choices[0];
                    receivedCompletionEvent = true;
                    if (StreamJson.Str(choice, "finish_reason") is { Length: > 0 } reason)
                    {
                        finished = true;
                        if (new[] { "length", "content_filter", "tool_calls", "function_call", "error" }.Contains(reason.Lowercased()))
                        {
                            terminalIssue = $"API 提前结束本轮（{reason}），已保留收到的内容。";
                        }
                    }
                }
                if (reportedModel is null && StreamJson.Str(json, "model") is { Length: > 0 } model)
                {
                    reportedModel = model;
                }
                if (StreamJson.Obj(json, "usage") is { } usage)
                {
                    var inp = StreamJson.IntVal(StreamJson.Field(usage, "prompt_tokens"), out var promptTokens) ? promptTokens
                        : StreamJson.IntVal(StreamJson.Field(usage, "input_tokens"), out var inputTokens) ? inputTokens : 0;
                    var outTokens = StreamJson.IntVal(StreamJson.Field(usage, "completion_tokens"), out var completionTokens) ? completionTokens
                        : StreamJson.IntVal(StreamJson.Field(usage, "output_tokens"), out var outputTokens) ? outputTokens : 0;
                    var tot = StreamJson.IntVal(StreamJson.Field(usage, "total_tokens"), out var totalTokens) ? totalTokens
                        : inp + outTokens;
                    var details = StreamJson.Obj(usage, "prompt_tokens_details");
                    var cached = StreamJson.IntVal(StreamJson.Field(details, "cached_tokens"), out var cachedTokens) ? cachedTokens
                        : StreamJson.IntVal(StreamJson.Field(usage, "prompt_cache_hit_tokens"), out var hitTokens) ? hitTokens
                        : StreamJson.IntVal(StreamJson.Field(usage, "cached_input_tokens"), out var cachedInputTokens) ? cachedInputTokens : 0;
                    var compDetails = StreamJson.Obj(usage, "completion_tokens_details");
                    var think = StreamJson.IntVal(StreamJson.Field(compDetails, "reasoning_tokens"), out var reasoningTokens) ? reasoningTokens : 0;
                    var snap = new TokenUsageSnapshot
                    {
                        InputTokens = Math.Max(inp, cached),
                        OutputTokens = outTokens,
                        ThinkingTokens = think,
                        CacheReadTokens = cached,
                        CacheWriteTokens = 0,
                        TotalTokens = tot
                    };
                    if (snap.HasData)
                    {
                        apiUsage = snap;
                        handle.RecordProgress();
                        onUsageUpdate(snap);
                    }
                }
                if (StreamJson.Field(json, "choices") is not { ValueKind: JsonValueKind.Array } deltaChoices
                    || deltaChoices.GetArrayLength() == 0
                    || StreamJson.Obj(deltaChoices[0], "delta") is not { } delta)
                {
                    continue;
                }
                if ((StreamJson.Str(delta, "reasoning_content") ?? StreamJson.Str(delta, "reasoning")) is { Length: > 0 } reasoning)
                {
                    accumulatedThinking += reasoning;
                    handle.RecordProgress();
                    onThinkingDelta(reasoning);
                }
                if (StreamJson.Str(delta, "content") is { Length: > 0 } content)
                {
                    accumulated += content;
                    handle.AppendOutput(content);
                    onStreamDelta(content);
                }
            }

            return new RunnerResult
            {
                FinalText = accumulated.Trim(),
                SessionId = null,
                Activities = [],
                ErrorKind = terminalIssue is not null ? RunnerErrorKind.Generic : (finished ? RunnerErrorKind.None : RunnerErrorKind.Network),
                ErrorMessage = terminalIssue ?? (finished ? null : "API 未返回有效的本轮完成事件，已保留收到的内容。"),
                DurationSeconds = Dates.Since(Dates.Now, start),
                ResolvedModel = reportedModel ?? requestedModel,
                Usage = apiUsage,
                ThinkingText = accumulatedThinking.Trim()
            };
        }
        catch (Exception error)
        {
            var kind = handle.IsCancelled || networkToken.IsCancellationRequested ? RunnerErrorKind.Cancelled : RunnerErrorKind.Network;
            return new RunnerResult
            {
                FinalText = accumulated,
                SessionId = null,
                Activities = [],
                ErrorKind = kind,
                ErrorMessage = kind == RunnerErrorKind.Cancelled ? "已停止" : $"网络连接失败：{error.Message}",
                DurationSeconds = Dates.Since(Dates.Now, start),
                ResolvedModel = reportedModel ?? requestedModel,
                Usage = apiUsage,
                ThinkingText = accumulatedThinking.Trim()
            };
        }
    }

    // MARK: - Helpers

    private static bool TryParseJson(string text, out JsonElement json)
    {
        json = default;
        try
        {
            using var document = JsonDocument.Parse(text);
            json = document.RootElement.Clone();
            return true;
        }
        catch (JsonException)
        {
            return false;
        }
    }

    private sealed record AgyStdinMessage(string @event, AgyStdinBody message);
    private sealed record AgyStdinBody(string content);
    private sealed record OpenAiChatRequest(string model, bool stream, OpenAiStreamOptions stream_options, OpenAiChatMessage[] messages);
    private sealed record OpenAiStreamOptions(bool include_usage);
    private sealed record OpenAiChatMessage(string role, string content);

    internal static string? OpenCodePermissionEnvironmentValue(
        ExecutionPermissionMode mode,
        string workingDirectory,
        string? existingValue = null)
    {
        var roots = OpenCodeReferenceRoots(workingDirectory);
        JsonObject config = [];
        if (existingValue is not null)
        {
            try
            {
                if (JsonNode.Parse(existingValue) is JsonObject parsed)
                {
                    config = parsed;
                }
            }
            catch (JsonException)
            {
                // Swift `try? JSONSerialization` — an unparsable value starts from an empty config.
            }
        }

        if (mode == ExecutionPermissionMode.Turbo)
        {
            if (config["external_directory"] is null)
            {
                config["external_directory"] = "allow";
            }
            else if (config["external_directory"] is JsonValue action
                     && action.TryGetValue<string>(out var actionText) && actionText.Lowercased() == "ask")
            {
                config["external_directory"] = "allow";
            }
            else if (config["external_directory"] is JsonObject turboRules)
            {
                if (turboRules["*"] is null)
                {
                    turboRules["*"] = "allow";
                }
                config["external_directory"] = turboRules;
            }
        }
        else
        {
            if (roots.Count == 0) return existingValue;
            var patterns = roots.SelectMany(root =>
            {
                var trimmed = root == "/" ? "" : root.TrimEnd('/');
                return new[] { $"{trimmed}/*", $"{trimmed}/**" };
            }).ToList();
            if (config["external_directory"] is null)
            {
                var rules = new JsonObject();
                foreach (var pattern in patterns) rules[pattern] = "allow";
                config["external_directory"] = rules;
            }
            else if (config["external_directory"] is JsonValue askAction
                     && askAction.TryGetValue<string>(out var askText) && askText.Lowercased() == "ask")
            {
                var rules = new JsonObject { ["*"] = "ask" };
                foreach (var pattern in patterns) rules[pattern] = "allow";
                config["external_directory"] = rules;
            }
            else if (config["external_directory"] is JsonObject existingRules)
            {
                foreach (var pattern in patterns.Where(pattern => existingRules[pattern] is null))
                {
                    existingRules[pattern] = "allow";
                }
                config["external_directory"] = existingRules;
            }
            else
            {
                return existingValue;
            }
        }

        try
        {
            return EncodeSorted(config);
        }
        catch
        {
            return existingValue;
        }
    }

    /// `JSONSerialization` with `.sortedKeys` + `.withoutEscapingSlashes`: keys sorted deterministically
    /// at every level, forward slashes emitted literally.
    private static string EncodeSorted(JsonObject node)
    {
        using var stream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(stream))
        {
            WriteSorted(writer, node);
        }
        return System.Text.Encoding.UTF8.GetString(stream.ToArray());
    }

    private static void WriteSorted(Utf8JsonWriter writer, JsonObject node)
    {
        writer.WriteStartObject();
        foreach (var pair in node.OrderBy(pair => pair.Key, StringComparer.Ordinal))
        {
            writer.WritePropertyName(pair.Key);
            switch (pair.Value)
            {
                case null:
                    writer.WriteNullValue();
                    break;
                case JsonObject nested:
                    WriteSorted(writer, nested);
                    break;
                case JsonArray array:
                    writer.WriteStartArray();
                    foreach (var item in array)
                    {
                        if (item is null) writer.WriteNullValue();
                        else item.WriteTo(writer);
                    }
                    writer.WriteEndArray();
                    break;
                default:
                    pair.Value?.WriteTo(writer);
                    break;
            }
        }
        writer.WriteEndObject();
    }

    private static List<string> OpenCodeReferenceRoots(string workingDirectory)
    {
        var canonical = Paths.RealPath(workingDirectory);
        var standardized = Path.GetFullPath(workingDirectory);
        var roots = new SortedSet<string>(StringComparer.Ordinal);
        foreach (var dir in new[] { canonical, standardized })
        {
            var parent = Paths.Parent(dir);
            if (Paths.FileName(parent) == "Tasks")
            {
                var root = Paths.Parent(parent);
                if (root.Length > 0 && root != "/" && root != Path.GetPathRoot(root))
                {
                    roots.Add(root);
                }
            }
        }
        return roots.ToList();
    }

    private RunnerResult MissingBinaryResult(string message, DateTimeOffset start)
    {
        return new RunnerResult
        {
            FinalText = "",
            SessionId = null,
            Activities = [],
            ErrorKind = RunnerErrorKind.Generic,
            ErrorMessage = message,
            DurationSeconds = Dates.Since(Dates.Now, start)
        };
    }

    /// Raw stderr bytes, trimmed to the suffix the Swift runner keeps (`Data(rawStderr.suffix(64 * 1024))`).
    private sealed class RawTail(int limit)
    {
        private readonly object _gate = new();
        private readonly List<byte> _bytes = [];

        public void Append(byte[] data)
        {
            lock (_gate)
            {
                _bytes.AddRange(data);
                if (_bytes.Count > limit)
                {
                    _bytes.RemoveRange(0, _bytes.Count - limit);
                }
            }
        }

        public string Text()
        {
            lock (_gate)
            {
                return _bytes.ToArray().LenientUtf8();
            }
        }
    }

    /// stdout bytes split into complete lines (`drainLines(from:)`), keeping the unfinished remainder.
    private sealed class LineBuffer
    {
        private readonly object _gate = new();
        private readonly List<byte> _data = [];

        public void Append(byte[] chunk)
        {
            lock (_gate) _data.AddRange(chunk);
        }

        public bool IsEmpty
        {
            get { lock (_gate) return _data.Count == 0; }
        }

        public List<string> DrainLines()
        {
            lock (_gate)
            {
                var lines = new List<string>();
                var start = 0;
                for (var index = 0; index < _data.Count; index++)
                {
                    if (_data[index] != (byte)'\n') continue;
                    var line = _data.GetRange(start, index - start).ToArray().LenientUtf8().Trim();
                    if (line.Length > 0) lines.Add(line);
                    start = index + 1;
                }
                if (start > 0) _data.RemoveRange(0, start);
                return lines;
            }
        }

        public string Remainder()
        {
            lock (_gate)
            {
                return _data.ToArray().LenientUtf8();
            }
        }
    }

    public static RunnerErrorKind ClassifyError(string raw)
    {
        var lower = raw.Lowercased();
        if (lower.Contains("429") || lower.Contains("rate limit") || lower.Contains("too many requests") || lower.Contains("quota") || lower.Contains("exhausted"))
        {
            return RunnerErrorKind.RateLimited;
        }
        if (System.Text.RegularExpressions.Regex.IsMatch(lower,
                @"\b(?:401|403|unauthori[sz]ed|not logged in|invalid api key|authentication|expired token|token (?:has )?expired|invalid (?:access )?token|login required|please (?:log|sign) in)\b"))
        {
            return RunnerErrorKind.AuthExpired;
        }
        if (lower.Contains("could not resolve") || lower.Contains("econnrefused") || lower.Contains("timed out") || lower.Contains("network") || lower.Contains("connection reset"))
        {
            return RunnerErrorKind.Network;
        }
        return RunnerErrorKind.Generic;
    }

    public static string HumanReadableError(RunnerErrorKind kind, string raw, int exitCode, DriverType? driver = null)
    {
        var snippet = Text.Prefix(raw, 280);
        switch (kind)
        {
            case RunnerErrorKind.RateLimited:
                return $"触发频率限制或额度暂满（不会盲目重跑，建议稍候或切换其他同事）。\n详情：{snippet}";
            case RunnerErrorKind.AuthExpired:
            {
                string hint;
                switch (driver)
                {
                    case DriverType.AgyCLI: hint = "请在终端运行 `agy`，按交互提示登录。"; break;
                    case DriverType.CodexCLI: hint = "请在终端运行 `codex login` 后重试。"; break;
                    case DriverType.OpencodeCLI: hint = "请在终端运行 `opencode auth login`，重新登录对应的供应商。"; break;
                    default: hint = "请在终端重新登录或更新 API Key。"; break;
                }
                return $"登录失效或未获得授权。{hint}\n详情：{snippet}";
            }
            case RunnerErrorKind.Network:
                return $"网络连接异常，请检查网络或代理设置。\n详情：{snippet}";
            case RunnerErrorKind.Cancelled:
                return "已停止";
            default:
                return snippet.Length == 0
                    ? $"CLI 异常退出（退出码 {exitCode}）"
                    : $"执行出错（退出码 {exitCode}）：{snippet}";
        }
    }
}
