using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Ports of OrchestratorProtocolsTests.swift. The first Swift test,
/// `parsesStructuredHandoffsWithoutExecutingQuotedExamples`, exercises the control-protocol parser
/// and was already ported with the storage batch ("Rooms: parses structured handoffs without
/// executing quoted examples" in RoomsChecks) — the parser is shared, so it is not duplicated here.
/// </summary>
[Checks("OrchestratorProtocol")]
public static class OrchestratorProtocolChecks
{
    internal static string NewFixtureDirectory()
    {
        var root = Path.Combine(Path.GetTempPath(), "crackcrew-orch-" + Guid.NewGuid().ToString("N")[..12]);
        Directory.CreateDirectory(root);
        return root;
    }

    internal static void TryDelete(string root)
    {
        try { Directory.Delete(root, true); } catch { }
    }

    internal static async Task Wait(Func<bool> done, int seconds = 20, string what = "fixture")
    {
        var deadline = DateTimeOffset.UtcNow + TimeSpan.FromSeconds(seconds);
        while (!done() && DateTimeOffset.UtcNow < deadline)
        {
            await Task.Delay(25);
        }
        Check.True(done(), "timed out waiting for " + what);
    }

    internal static (AgentConfig Author, AgentConfig Reviewer) Agents()
    {
        var author = AgentConfig.DefaultRoster()[0] with { Id = "author", Handle = "author", Driver = DriverType.CustomCLI };
        var reviewer = author with { Id = "reviewer", Handle = "reviewer" };
        return (author, reviewer);
    }

    /// OrchestratorProtocolsTests.multiStepRelayContinuesWhenTodoDoneFollowsNextDirective
    [Check("OrchestratorProtocol: multi-step relay continues when TODO-DONE follows NEXT")]
    public static async Task MultiStepRelayContinuesWhenTodoDoneFollowsNextDirective()
    {
        var root = NewFixtureDirectory();
        try
        {
            var workspace = new WorkspaceManager(root);
            var runner = new FourStepRelayTestRunner();
            var store = new OrchestratorStore(workspace, new GalaxyRAGEngine(workspace.RootURL), runner,
                skipAutomaticDiscovery: true);
            await Wait(() => !store.IsLoadingData, what: "store load");
            var lead = AgentConfig.DefaultRoster()[0] with { Id = "lead", Handle = "hy4", Name = "HY4", Driver = DriverType.CustomCLI };
            var budgeter = lead with { Id = "budgeter", Handle = "dsfree", Name = "DeepSeek" };
            var ops = lead with { Id = "ops", Handle = "mimo", Name = "MiMo" };
            store.Agents = new ValueList<AgentConfig>([lead, budgeter, ops]);
            store.ActiveOrchestratorId = lead.Id;
            store.MaxAutoHops = 3;
            store.SelectPermissionMode(ExecutionPermissionMode.Safe);
            var room = store.CreateNewRoom("Relay chain fixture", customMemberIds: [lead.Id, budgeter.Id, ops.Id]);
            store.UpdateRoom(room.Id, stored => stored.HasAutoTitled = true);

            store.SendUserMessage("请按专长接力完成 4 步筹备包");
            await Wait(() => !store.AnyAgentBusyInCurrentRoom, what: "relay chain");

            Check.True(runner.CallOrder.SequenceEqual(["hy4", "dsfree", "mimo", "hy4"]),
                "call order was " + string.Join(",", runner.CallOrder));
            var todos = store.CurrentRoom?.Todos;
            Check.NotNull(todos, "the room keeps the four-step plan");
            Check.True(todos!.All(item => item.Status == TodoItemStatus.Done), "every step is done");
            var agentMessages = (store.CurrentRoom?.Messages ?? []).Where(message => message.SenderType == MessageSenderType.Agent).ToList();
            Check.Equal(4, agentMessages.Count, "agent replies");
            Check.True(agentMessages.All(message => !message.Content.Contains("[[NEXT:") && !message.Content.Contains("[[TODO-DONE:")),
                "protocol markers are stripped from stored replies");
            await store.PrepareToQuit();
            await Wait(() => !store.IsGalaxyRefreshing, what: "galaxy drain");
        }
        finally { TryDelete(root); }
    }

    /// OrchestratorProtocolsTests.promptOmitsFutureRequestsAndRemovesAcknowledgedBrief
    [Check("OrchestratorProtocol: prompt omits future requests and removes an acknowledged brief")]
    public static void PromptOmitsFutureRequestsAndRemovesAcknowledgedBrief()
    {
        var (author, _) = Agents();
        var precedingReply = new ChatMessage
        {
            SenderType = MessageSenderType.Agent, AgentId = author.Id, SenderName = author.Name, Content = "OLD_REPLY"
        };
        var room = new TaskRoom { Title = "Prompt fixture", FolderName = "prompt-fixture" };
        room.Messages =
        [
            precedingReply,
            new ChatMessage { SenderType = MessageSenderType.User, SenderName = "我", Content = "QUEUED_REQUEST" },
            new ChatMessage { SenderType = MessageSenderType.User, SenderName = "我", Content = "FUTURE_REQUEST" }
        ];
        var context = new PromptContextBuilder.Context(["same.md"], null, null);
        var acknowledged = new PromptContextBuilder.Delivery("fixture", precedingReply.Id,
            new PromptContextBuilder.Context(["same.md"], "OLD_BRIEF", null));
        var prompt = PromptContextBuilder.Build(
            author, room, [author], "QUEUED_REQUEST", context, acknowledged, "", null,
            isOrchestrator: true, hasExistingSession: true, queuedRequestIndex: 1,
            includeRequestInHistory: false, reviewPrompt: null);
        Check.Equal(2, prompt.Split("QUEUED_REQUEST").Length, "the queued request appears once");
        Check.False(prompt.Contains("FUTURE_REQUEST"), "future requests stay out of the prompt");
        Check.False(prompt.Contains("OLD_REPLY"), "the acknowledged reply is dropped");
        Check.False(prompt.Contains("OLD_BRIEF"), "the acknowledged brief is dropped");
        Check.True(prompt.Contains("当前没有任务简报"), "the missing brief is stated");
        Check.False(prompt.Contains("工作区文件更新"), "unchanged files are not re-announced");
    }

    /// OrchestratorProtocolsTests.cooldownExpiresOnItsOwn
    [Check("OrchestratorProtocol: the automatic relay cooldown expires on its own")]
    public static void CooldownExpiresOnItsOwn()
    {
        var failures = new AutomaticRelayFailures();
        var now = DateTimeOffset.FromUnixTimeSeconds(1_000);
        failures.Record(now, null);
        Check.Null(failures.Reason(now), "a single failure does not block");
        failures.Record(now.Adding(1), null);
        Check.True(failures.Reason(now.Adding(10)) != null, "two close failures cool down");
        Check.Null(failures.Reason(now.Adding(182)), "the cooldown expires");
        failures.Record(now.Adding(200), now.Adding(300));
        Check.Equal("暂处于限流冷却", failures.Reason(now.Adding(201)), "a retry date freezes the relay");
        Check.Null(failures.Reason(now.Adding(300)), "the rate-limit window expires too");
    }

    /// OrchestratorProtocolsTests.automaticRelayWaitsForManualRetry([.rateLimited])
    [Check("OrchestratorProtocol: automatic relay waits for manual retry after a rate limit")]
    public static Task AutomaticRelayWaitsForManualRetryRateLimited()
        => AutomaticRelayWaitsForManualRetry([RunnerErrorKind.RateLimited]);

    /// OrchestratorProtocolsTests.automaticRelayWaitsForManualRetry([.authExpired, .generic])
    [Check("OrchestratorProtocol: automatic relay waits for manual retry after repeated failures")]
    public static Task AutomaticRelayWaitsForManualRetryRepeatedFailures()
        => AutomaticRelayWaitsForManualRetry([RunnerErrorKind.AuthExpired, RunnerErrorKind.Generic]);

    private static async Task AutomaticRelayWaitsForManualRetry(IReadOnlyList<RunnerErrorKind> failureKinds)
    {
        var root = NewFixtureDirectory();
        try
        {
            var workspace = new WorkspaceManager(root);
            var runner = new HandoffTestRunner([.. failureKinds, RunnerErrorKind.None, RunnerErrorKind.None]);
            var store = new OrchestratorStore(workspace, new GalaxyRAGEngine(workspace.RootURL), runner,
                skipAutomaticDiscovery: true);
            await Wait(() => !store.IsLoadingData, what: "store load");
            var (author, reviewer) = Agents();
            store.Agents = new ValueList<AgentConfig>([author, reviewer]);
            store.ActiveOrchestratorId = author.Id;
            store.SelectPermissionMode(ExecutionPermissionMode.Safe);
            var room = store.CreateNewRoom("Cooldown fixture", customMemberIds: [author.Id, reviewer.Id]);
            store.UpdateRoom(room.Id, stored => stored.HasAutoTitled = true);

            foreach (var _ in failureKinds)
            {
                store.SendUserMessage("@reviewer 手动核对当前材料");
                await Wait(() => !store.AnyAgentBusyInCurrentRoom, what: "failing turn");
            }
            Check.Equal(failureKinds.Count, runner.ReviewerCalls, "the reviewer ran once per failure");

            store.SendUserMessage("@author 开始协作");
            await Wait(() => !store.AnyAgentBusyInCurrentRoom, what: "blocked relay turn");
            Check.Equal(failureKinds.Count, runner.ReviewerCalls, "the automatic relay is paused");
            Check.True((store.CurrentRoom?.Messages ?? []).Any(message =>
                message.Content.Contains("自动接力暂缓") && message.Content.Contains("手动 @reviewer")),
                "the pause is reported in chat");

            store.SendUserMessage("@reviewer 手动重试");
            await Wait(() => !store.AnyAgentBusyInCurrentRoom, what: "manual retry");
            Check.Equal(failureKinds.Count + 1, runner.ReviewerCalls, "a manual mention resets the pause");

            store.SendUserMessage("@author 重新开始协作");
            await Wait(() => !store.AnyAgentBusyInCurrentRoom, what: "second automatic relay");
            Check.Equal(failureKinds.Count + 2, runner.ReviewerCalls, "the relay resumes after a success");
            await store.PrepareToQuit();
            await Wait(() => !store.IsGalaxyRefreshing, what: "galaxy drain");
        }
        finally { TryDelete(root); }
    }

    /// Swift `private actor HandoffTestRunner`.
    private sealed class HandoffTestRunner(RunnerErrorKind[] outcomes) : AgentTurnRunning
    {
        private readonly object _gate = new();
        private RunnerErrorKind[] _outcomes = outcomes;
        private int _reviewerCalls;

        public int ReviewerCalls { get { lock (_gate) return _reviewerCalls; } }

        public Task<RunnerResult> Run(
            AgentConfig agent, string prompt, string workingDirectory, string? sessionId,
            bool readOnly, ExecutionPermissionMode permissionMode, ActiveRunHandle handle,
            Action<string> onStreamDelta, Action<string> onActivity,
            Action<string> onThinkingDelta, Action<TokenUsageSnapshot> onUsageUpdate)
        {
            if (agent.Id == "author")
            {
                return Task.FromResult(new RunnerResult
                {
                    FinalText = "请继续。\n[[NEXT: @reviewer | 阅读材料并回复]]",
                    SessionId = null,
                    Activities = [],
                    ErrorKind = RunnerErrorKind.None,
                    ErrorMessage = null,
                    DurationSeconds = 0
                });
            }
            RunnerErrorKind kind;
            lock (_gate)
            {
                _reviewerCalls++;
                kind = _outcomes.Length > 0 ? _outcomes[0] : RunnerErrorKind.None;
                _outcomes = _outcomes[1..];
            }
            return Task.FromResult(new RunnerResult
            {
                FinalText = kind == RunnerErrorKind.None ? "已完成" : "",
                SessionId = null,
                Activities = [],
                ErrorKind = kind,
                ErrorMessage = kind == RunnerErrorKind.None ? null : "测试错误",
                DurationSeconds = 0
            });
        }
    }

    /// Swift `private actor FourStepRelayTestRunner`.
    private sealed class FourStepRelayTestRunner : AgentTurnRunning
    {
        private readonly object _gate = new();
        private readonly List<string> _callOrder = [];

        public List<string> CallOrder { get { lock (_gate) return [.. _callOrder]; } }

        public Task<RunnerResult> Run(
            AgentConfig agent, string prompt, string workingDirectory, string? sessionId,
            bool readOnly, ExecutionPermissionMode permissionMode, ActiveRunHandle handle,
            Action<string> onStreamDelta, Action<string> onActivity,
            Action<string> onThinkingDelta, Action<TokenUsageSnapshot> onUsageUpdate)
        {
            List<string> order;
            lock (_gate)
            {
                _callOrder.Add(agent.Handle);
                order = [.. _callOrder];
            }
            var todoToken = ExtractTodoDoneToken(prompt);
            string reply;
            switch (order.Count)
            {
                case 1:
                    reply = """
                    已完成第 1 步定盘。
                    [[TODO]]
                    - [x] 定盘规范 | @hy4
                    - [ ] 预算表 | @dsfree
                    - [ ] 执行清单 | @mimo
                    - [ ] 验算定稿 | @hy4
                    [[/TODO]]
                    [[NEXT: @dsfree | 起草预算表]]
                    """;
                    break;
                case 2:
                    reply = $"已完成预算表。\n\n[[NEXT: @mimo | 起草执行清单]]\n{todoToken ?? ""}";
                    break;
                case 3:
                    reply = $"已完成执行清单。\n\n[[NEXT: @hy4 | 审计修订并定稿交付]]\n{todoToken ?? ""}";
                    break;
                default:
                    reply = $"全部验算并修订定稿完成。\n\n{todoToken ?? ""}";
                    break;
            }
            return Task.FromResult(new RunnerResult
            {
                FinalText = reply,
                SessionId = "session-" + agent.Handle,
                Activities = [],
                ErrorKind = RunnerErrorKind.None,
                ErrorMessage = null,
                DurationSeconds = 0
            });
        }

        private static string? ExtractTodoDoneToken(string prompt)
        {
            var match = System.Text.RegularExpressions.Regex.Match(prompt, @"\[\[TODO-DONE:\s*[0-9A-Fa-f-]+\]\]");
            return match.Success ? match.Value : null;
        }
    }
}
