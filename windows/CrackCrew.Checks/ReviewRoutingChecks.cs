using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Ports of ReviewRoutingChecks.swift (the `StabilityTests` review cases).
/// WIN: the custom-CLI fixtures speak PowerShell instead of `/bin/zsh` case-statements; the
/// prompts arrive as one single-quoted PowerShell string through `{{prompt}}`, and the fixture
/// output is forced to UTF-8 because the storage decoder reads UTF-8 lines.
/// </summary>
[Checks("ReviewRouting")]
public static class ReviewRoutingChecks
{
    private const string Utf8 = "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; ";

    /// ReviewRoutingChecks.testReviewDoesNotInterceptWorkspaceActions
    [Check("ReviewRouting: review detection does not intercept workspace actions")]
    public static void ReviewDoesNotInterceptWorkspaceActions()
    {
        var reviewer = AgentConfig.DefaultRoster()[0] with
        {
            Id = "checkpoint-author", Handle = "checkpoint-author", IsEnabled = true
        };
        (string Text, bool IsReview)[] requests =
        [
            ("@checkpoint-author Delete this report", false),
            ("@checkpoint-author 先检查一下，然后执行 git checkout release", false),
            ("@checkpoint-author check this and run `git switch release`", false),
            ("@checkpoint-author check this and refactor the parser", false),
            ("@checkpoint-author 帮我检查并重构解析器", false),
            ("@checkpoint-author 先检查一下再运行git checkout release", false),
            ("@checkpoint-author 审查 `git checkout` 的文档", true),
            ("@checkpoint-author check this and run git checkout --help", true),
            ("@checkpoint-author check this", true)
        ];
        foreach (var (text, isReview) in requests)
        {
            var review = WatchdogService.DetectExplicitReview(text, [reviewer], [reviewer], []);
            Check.Equal(isReview, review != null, "review detection for: " + text);
        }
    }

    /// RegressionChecks.testDriverEventContracts — the tail that pins explicit-review routing rules.
    [Check("ReviewRouting: multi-step creation prompts are not hijacked as reviews")]
    public static void MultiStepCreationPromptsAreNotHijackedAsReviews()
    {
        var roster = AgentConfig.DefaultRoster();
        var ds = roster.First(agent => agent.Handle == "deepseek");
        var neon = roster.First(agent => agent.Handle == "neon");
        var gpt = roster.First(agent => agent.Handle == "gpt");
        const string multiStepReviewPrompt =
            "帮我分三步做一份方案：\n1. 让 @deepseek 起草 draft.md\n2. 由 @neon 合并 launch.md\n3. 让 @gpt 复核并直接修订 launch.md";
        var multiMatch = WatchdogService.DetectExplicitReview(multiStepReviewPrompt, [ds, neon, gpt], roster, []);
        Check.True(multiMatch == null, "a three-step plan is not a review");
        var pureReview = WatchdogService.DetectExplicitReview("@gpt 请审查 @neon 刚才的方案", [gpt, neon], roster, []);
        Check.Equal(gpt.Id, pureReview?.Supervisor.Id, "the supervisor");
        Check.Equal(neon.Id, pureReview?.Target?.Id, "the target");
    }

    /// ReviewRoutingChecks.testReviewEvidenceUsesActualChangedPaths
    [Check("ReviewRouting: review evidence uses the actual changed paths")]
    public static async Task ReviewEvidenceUsesActualChangedPaths()
    {
        var root = OrchestratorProtocolChecks.NewFixtureDirectory();
        try
        {
            var workspace = new WorkspaceManager(root);
            var store = new OrchestratorStore(workspace, new GalaxyRAGEngine(workspace.RootURL), CLIRunner.Shared,
                skipAutomaticDiscovery: true);
            await OrchestratorProtocolChecks.Wait(() => !store.IsLoadingData, what: "store load");
            var writer = AgentConfig.DefaultRoster()[0] with
            {
                Id = "evidence-writer", Handle = "writer", Driver = DriverType.CustomCLI,
                CustomCommandTemplate = Utf8 + "New-Item added.md -ItemType File -Force | Out-Null; "
                    + "Set-Content updated.md 'new'; Remove-Item obsolete.md; Write-Output writer-complete"
            };
            var reviewer = writer with
            {
                Id = "evidence-reviewer", Handle = "reviewer",
                // The write probe succeeds only outside the read-only review sandbox.
                CustomCommandTemplate = Utf8 + "if (New-Item review-write-probe -ItemType File -ErrorAction SilentlyContinue) "
                    + "{ Write-Output write-allowed; exit }; "
                    + "$p = {{prompt}}; "
                    + "if ($p.Contains('已核实的发现') -and $p.Contains('没法核实的') -and $p.Contains('同根因合并') "
                    + "-and $p.Contains('新建 \"added.md\"') -and $p.Contains('删除 \"obsolete.md\"') "
                    + "-and $p.Contains('修改 \"updated.md\"')) { Write-Output verified-first-review } "
                    + "else { Write-Output missing-review-evidence }"
            };
            store.Agents = new ValueList<AgentConfig>([writer, reviewer]);
            store.ActiveOrchestratorId = writer.Id;
            store.SelectPermissionMode(ExecutionPermissionMode.Auto);
            var room = store.CreateNewRoom("Review evidence fixture", customMemberIds: [writer.Id, reviewer.Id]);
            store.UpdateRoom(room.Id, stored => stored.HasAutoTitled = true);
            var directory = await workspace.EnsureRoomReady(room, [writer, reviewer]);
            File.WriteAllText(Paths.Append(directory, "updated.md"), "old");
            File.WriteAllText(Paths.Append(directory, "obsolete.md"), "old");
            File.WriteAllText(Paths.Append(directory, "unrelated.md"), "reference");

            store.SendUserMessage("@writer 请整理测试文档");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, what: "writer turn");
            var contribution = (store.CurrentRoom?.Messages ?? [])
                .LastOrDefault(message => message.AgentId == writer.Id);
            Check.NotNull(contribution, "the writer reply");
            Check.Equal("writer-complete", contribution!.Content, "the writer reply text");
            var changes = contribution.WorkspaceChanges;
            Check.NotNull(changes, "the round recorded file changes");
            Check.True(changes!.Select(change => change.Path)
                    .SequenceEqual(["added.md", "obsolete.md", "updated.md"]),
                "changed paths were " + string.Join(",", changes!.Select(change => change.Path)));
            Check.True(changes!.Select(change => change.Kind)
                    .SequenceEqual([ReviewFileChangeKind.Added, ReviewFileChangeKind.Deleted, ReviewFileChangeKind.Modified]),
                "changed kinds");

            store.SendUserMessage("@reviewer 请审查 @writer 刚才的工作");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, what: "first review");
            var initialReview = (store.CurrentRoom?.Messages ?? [])
                .LastOrDefault(message => message.AgentId == reviewer.Id);
            Check.NotNull(initialReview, "the first review reply");
            Check.Equal("verified-first-review", initialReview!.Content, "the review saw the exact evidence");
            Check.Equal(contribution.Id, initialReview.ReviewReceipt?.SubjectReplyID, "the receipt binds the subject");
            Check.False(File.Exists(Paths.Append(directory, "review-write-probe")),
                "the review sandbox stayed read-only");

            store.Agents[1].CustomCommandTemplate = Utf8 + "$p = {{prompt}}; "
                + "if ($p.Contains('同一对象的后续复核') -and $p.Contains('高风险或中风险') "
                + "-and $p.Contains('停止反复派发复核')) { Write-Output verified-follow-up } "
                + "else { Write-Output missing-follow-up }";
            store.SendUserMessage("@reviewer 请再审查 @writer 刚才的工作");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, what: "follow-up review");
            Check.Equal("verified-follow-up", store.CurrentRoom?.Messages.LastOrDefault()?.Content,
                "the follow-up is recognised");

            store.Agents[1].CustomCommandTemplate = Utf8 + "$p = {{prompt}}; "
                + "if ($p.Contains('同一对象的后续复核')) { Write-Output incorrect-follow-up } "
                + "else { Write-Output independent-review }";
            store.SendUserMessage("@reviewer 请审查 @writer 的 updated.md");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, what: "scoped review");
            Check.Equal("independent-review", store.CurrentRoom?.Messages.LastOrDefault()?.Content,
                "a new scope is an independent review");

            store.Agents[0].CustomCommandTemplate = Utf8 + "$p = {{prompt}}; "
                + "if ($p.Contains('审阅意见是待核验的线索') -and $p.Contains('证据不足的意见暂不采纳')) "
                + "{ Write-Output checked-review } else { Write-Output missing-review-handoff }";
            store.SendUserMessage("@writer 请处理上面的评语");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, what: "handoff turn");
            Check.Equal("checked-review", store.CurrentRoom?.Messages.LastOrDefault()?.Content,
                "the review-handoff note reaches the next turn");
            await store.PrepareToQuit();
        }
        finally { OrchestratorProtocolChecks.TryDelete(root); }
    }
}
