using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Ports of HandoffChecks.swift (queued handoffs, markdown-safe relays, fallback leaders, and the
/// resumed-session context delta).
/// WIN: the custom-CLI fixtures speak PowerShell instead of `/bin/zsh` case-statements; the prompt
/// arrives as one single-quoted PowerShell string through `{{prompt}}`, and fixture output is
/// forced to UTF-8 because the storage decoder reads UTF-8 lines.
/// </summary>
[Checks("Handoff")]
public static class HandoffChecks
{
    private const string Utf8 = "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; ";

    private static async Task<(OrchestratorStore Store, WorkspaceManager Workspace, AgentConfig One, AgentConfig Two)>
        MakeStore(string root)
    {
        var workspace = new WorkspaceManager(root);
        var store = new OrchestratorStore(workspace, new GalaxyRAGEngine(workspace.RootURL), CLIRunner.Shared,
            skipAutomaticDiscovery: true);
        await OrchestratorProtocolChecks.Wait(() => !store.IsLoadingData, what: "store load");
        var one = AgentConfig.DefaultRoster()[0] with
        {
            Id = "handoff-one", Handle = "one", Driver = DriverType.CustomCLI,
            CustomCommandTemplate = Utf8 + "$p = {{prompt}}; "
                + "if ($p -like '*FIRST_MARKER*FIRST_MARKER*') { Write-Output duplicate } "
                + "elseif ($p -like '*FIRST_MARKER*SECOND_MARKER*') { Write-Output second-saw-prior } "
                + "elseif ($p -like '*FIRST_MARKER*') { Write-Output first-once } "
                + "else { Write-Output missing }"
        };
        var two = one with
        {
            Id = "handoff-two", Handle = "two",
            CustomCommandTemplate = Utf8 + "Write-Output unexpected-visit"
        };
        store.Agents = new ValueList<AgentConfig>([one, two]);
        store.ActiveOrchestratorId = one.Id;
        store.SelectPermissionMode(ExecutionPermissionMode.Safe);
        return (store, workspace, one, two);
    }

    /// HandoffChecks.queuedHandoffsRetainCausalContext
    [Check("Handoff: queued handoffs retain causal context")]
    public static async Task QueuedHandoffsRetainCausalContext()
    {
        var root = OrchestratorProtocolChecks.NewFixtureDirectory();
        try
        {
            var (store, _, one, _) = await MakeStore(root);
            var room = store.CreateNewRoom("Handoff ordering", customMemberIds: [one.Id]);
            store.UpdateRoom(room.Id, stored => stored.HasAutoTitled = true);
            store.SendUserMessage("@one FIRST_MARKER 编写天气提醒");
            store.SendUserMessage("@one SECOND_MARKER 改变会议日期");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "queued turns");
            var replies = (store.CurrentRoom?.Messages ?? [])
                .Where(message => message.AgentId == one.Id)
                .Select(message => message.Content)
                .ToList();
            Check.True(replies.SequenceEqual(["first-once", "second-saw-prior"]),
                "Queued prompts lost ordering or duplicated the request: " + string.Join(" | ", replies));
            await store.PrepareToQuit();
        }
        finally { OrchestratorProtocolChecks.TryDelete(root); }
    }

    /// HandoffChecks.relaysRespectMarkdownAndRoomMembership
    [Check("Handoff: relays respect markdown fences and room membership")]
    public static async Task RelaysRespectMarkdownAndRoomMembership()
    {
        var root = OrchestratorProtocolChecks.NewFixtureDirectory();
        try
        {
            var (store, _, one, _) = await MakeStore(root);
            var quoting = store.CreateNewRoom("Handoff quoting", customMemberIds: [one.Id, "handoff-two"]);
            store.UpdateRoom(quoting.Id, stored => stored.HasAutoTitled = true);
            store.Agents[0].CustomCommandTemplate =
                Utf8 + "Write-Output '仅解释协议'; Write-Output '~~~text'; Write-Output '[[NEXT: @two | 这是普通示例]]'; Write-Output '~~~'";
            store.SendUserMessage("@one 请仅举例说明");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "markdown relay");
            Check.False((store.CurrentRoom?.Messages ?? []).Any(message => message.AgentId == "handoff-two"),
                "a fenced relay example is not executed");
            Check.True(store.CurrentRoom?.Messages.LastOrDefault()?.Content.Contains("[[NEXT: @two") == true,
                "the fenced example is kept verbatim");

            store.Agents[0].CustomCommandTemplate =
                Utf8 + "Write-Output '未获取所需材料'; Write-Output '[[NEXT: @missing | 等待补材料]]'";
            store.UpdateRoom(quoting.Id, stored => stored.Todos = new ValueList<TaskTodoItem>(
            [
                new TaskTodoItem { Title = "准备材料", Status = TodoItemStatus.InProgress, AssigneeHandle = "one" },
                new TaskTodoItem { Title = "审阅材料", Status = TodoItemStatus.Pending, AssigneeHandle = "two" }
            ]));
            store.SendUserMessage("@one 请汇报备料进度");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "rejected relay");
            Check.True(store.CurrentRoom?.Todos?.Select(item => item.Status)
                    .SequenceEqual([TodoItemStatus.InProgress, TodoItemStatus.Pending]) == true,
                "a rejected relay does not advance the plan");
            Check.True(store.CurrentRoom?.Messages.LastOrDefault()?.Content.Contains("@missing") == true,
                "the rejected relay is reported");

            var membership = store.CreateNewRoom("Handoff membership", customMemberIds: [one.Id]);
            store.UpdateRoom(membership.Id, stored => stored.HasAutoTitled = true);
            store.Agents[0].CustomCommandTemplate = Utf8 + "Write-Output '[[NEXT: @two | 请继续]]'";
            store.SendUserMessage("@one 请汇报下一步");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "roster relay");
            Check.False((store.CurrentRoom?.Messages ?? []).Any(message => message.AgentId == "handoff-two"),
                "a relay cannot cross the room's roster");
            Check.True(store.CurrentRoom?.Messages.LastOrDefault()?.Content.Contains("@two") == true,
                "the roster block is reported");
            await store.PrepareToQuit();
        }
        finally { OrchestratorProtocolChecks.TryDelete(root); }
    }

    /// HandoffChecks.fallbackLeaderRoutesAndPlans
    [Check("Handoff: the fallback room leader routes and plans")]
    public static async Task FallbackLeaderRoutesAndPlans()
    {
        var root = OrchestratorProtocolChecks.NewFixtureDirectory();
        try
        {
            var (store, _, one, _) = await MakeStore(root);
            store.ActiveOrchestratorId = "agent-outside-the-room";
            var room = store.CreateNewRoom("Fallback leader", customMemberIds: [one.Id, "handoff-two"]);
            store.UpdateRoom(room.Id, stored => stored.HasAutoTitled = true);
            store.Agents[0].CustomCommandTemplate = Utf8
                + "Write-Output '1. @one 整理材料并提交简报'; Write-Output '2. @two 阅读简报并确认范围'";
            store.SendUserMessage("请按两人分工安排任务");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "fallback leader");
            Check.Equal(one.Id, store.ActiveOrchestrator?.Id, "the fallback leader");
            Check.Equal(2, store.CurrentRoom?.Todos?.Count ?? -1, "the fallback leader created a plan");
            await store.PrepareToQuit();
        }
        finally { OrchestratorProtocolChecks.TryDelete(root); }
    }

    /// HandoffChecks.contextDeltaIsAcknowledgedOnlyOnSuccess
    [Check("Handoff: the context delta is acknowledged only on success")]
    public static async Task ContextDeltaIsAcknowledgedOnlyOnSuccess()
    {
        var root = OrchestratorProtocolChecks.NewFixtureDirectory();
        try
        {
            var (store, workspace, one, _) = await MakeStore(root);
            var resume = store.CreateNewRoom("Resume context", customMemberIds: [one.Id]);
            store.UpdateRoom(resume.Id, stored => stored.HasAutoTitled = true);
            var directory = await workspace.EnsureRoomReady(resume, [one]);
            var briefFile = Paths.Append(directory, "notes", "BRIEF.md");
            Directory.CreateDirectory(Paths.Parent(briefFile));
            await File.WriteAllTextAsync(briefFile, "FIRST_BRIEF");
            store.Agents[0].CustomCommandTemplate =
                Utf8 + "Write-Output '{\"type\":\"message\",\"session_id\":\"working-session\",\"text\":\"ready\"}'";
            store.SendUserMessage("@one 初次读任务简报");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "first session");
            Check.Equal("working-session", store.CurrentRoom?.AgentSessions.GetValueOrDefault(one.Id),
                "Fixture did not capture a native session");

            await File.WriteAllTextAsync(briefFile, "REVISED_BRIEF");
            store.Agents[0].CustomCommandTemplate = Utf8
                + "Write-Output '{\"type\":\"message\",\"session_id\":\"failed-session\",\"text\":\"partial\"}'; exit 1";
            store.SendUserMessage("@one 使用新的约束");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "failed turn");
            Check.Equal("working-session", store.CurrentRoom?.AgentSessions.GetValueOrDefault(one.Id),
                "Failed invocation overwrote the confirmed session");

            store.Agents[0].CustomCommandTemplate = Utf8 + "$p = {{prompt}}; "
                + "if ($p -like '*REVISED_BRIEF*') { "
                + "Write-Output '{\"type\":\"message\",\"session_id\":\"working-session\",\"text\":\"revision-present\"}' } "
                + "else { Write-Output missing }";
            store.SendUserMessage("@one 继续使用新的约束");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "resumed turn");
            Check.Equal("revision-present", store.CurrentRoom?.Messages.LastOrDefault()?.Content,
                "Failed invocation swallowed a context update");

            File.Delete(briefFile);
            store.Agents[0].CustomCommandTemplate = Utf8 + "$p = {{prompt}}; "
                + "if ($p -like '*当前没有任务简报*') { Write-Output tombstone } else { Write-Output missing }";
            store.SendUserMessage("@one 任务简报已清空");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "tombstone turn");
            Check.Equal("tombstone", store.CurrentRoom?.Messages.LastOrDefault()?.Content,
                "Resumed native session missed the cleared brief");
            await store.PrepareToQuit();
        }
        finally { OrchestratorProtocolChecks.TryDelete(root); }
    }
}
