using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Ports of the RegressionChecks.swift (StabilityTests) cases that target the orchestrator layer.
/// Already ported elsewhere from the same Swift file and therefore not duplicated here:
/// testUndoHistoryOwnership / testUndoDeletionAndPreserveUserDraft / testUndoRefusesOverlappingEdit
/// (HistoryChecks), testUsageAppendAndMigration / testRepositoryImportsLegacyAndPersistsIncrementalUpdates /
/// testInfrastructureKeepsLocalSkillAndCustomInstructions (RoomsChecks), testSameTimestampGalaxyEdit /
/// testGalaxyIncrementalDeleteAndRollback / testGalaxyEdgeIndexKeepsVisibleOrder /
/// testGalaxyQuadtreeBuildsCoincidentStars / testGalaxyIndexesAndSearchesLongText /
/// testIncrementalEdgesMatchRebuild (GalaxyChecks), testPartialCLIFailure and the driver-event
/// contract halves of testDriverEventContracts (CliChecks), testWorkspacePermissions /
/// testSubprocessDrainsOutputAndInputBeforeReturning / testSubprocessTimeout (SandboxChecks).
/// Skipped with reason: the `git checkout` PWD/OLDPWD/INIT_CWD half of testDriverEventContracts
/// pins POSIX login-shell environment handling (`/bin/sh -c` with a canonical PWD) — the Windows
/// runner never launches a login shell, and Subprocess already sets the working directory through
/// the process attribute, so the macOS assertion has no Windows counterpart.
/// WIN: the fixture CLIs are node scripts behind npm-style `.cmd` shims (the runner resolves those
/// to `node.exe <entry>`, exactly like real npm-installed CLIs) and the custom-CLI fixtures speak
/// PowerShell instead of `/bin/zsh`; their output is forced to UTF-8.
/// </summary>
[Checks("Regression")]
public static class RegressionChecks
{
    private const string Utf8 = "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; ";

    /// RegressionChecks.testFastCatalogIsPublishedWhileAnotherDriverIsBusy
    [Check("Regression: a fast catalog is published while another driver is busy")]
    public static async Task FastCatalogIsPublishedWhileAnotherDriverIsBusy()
    {
        var root = OrchestratorProtocolChecks.NewFixtureDirectory();
        try
        {
            var marker = Paths.Append(root, "continue");
            var driver = Paths.Append(root, "slow-agy.cmd");
            var quickDriver = Paths.Append(root, "quick-opencode.cmd");
            File.WriteAllText(Paths.Append(root, "slow-agy.js"),
                "const fs = require('fs'), path = require('path');\n"
                + "const marker = path.join(__dirname, 'continue');\n"
                + "const deadline = Date.now() + 15000;\n"
                + "while (!fs.existsSync(marker) && Date.now() < deadline) "
                + "{ Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50); }\n"
                + "console.log('agy-catalog-fixture');\n");
            File.WriteAllText(Paths.Append(root, "quick-opencode.js"), "console.log('fixture/catalog');\n");
            // npm-style shims: the runner resolves them to `node.exe <entry>` without cmd.exe.
            File.WriteAllText(driver, "@ECHO off\r\n\"%dp0%\\slow-agy.js\" %*\r\n");
            File.WriteAllText(quickDriver, "@ECHO off\r\n\"%dp0%\\quick-opencode.js\" %*\r\n");

            var workspace = new WorkspaceManager(OrchestratorProtocolChecks.NewFixtureDirectory());
            var store = new OrchestratorStore(workspace, new GalaxyRAGEngine(workspace.RootURL), CLIRunner.Shared,
                skipAutomaticDiscovery: true);
            await OrchestratorProtocolChecks.Wait(() => !store.IsLoadingData, what: "store load");
            var slow = AgentConfig.DefaultRoster()[0] with { Driver = DriverType.AgyCLI, BinaryPath = driver };
            var quick = slow with { Driver = DriverType.OpencodeCLI, BinaryPath = quickDriver };
            store.Agents = new ValueList<AgentConfig>([slow, quick]);

            store.RefreshModelCatalogsInBackground(forceRefresh: true);
            await OrchestratorProtocolChecks.Wait(
                () => store.ModelOptions(DriverType.OpencodeCLI).FirstOrDefault()?.Id == "fixture/catalog",
                what: "the quick opencode catalog");
            Check.True(store.IsCatalogLoading(DriverType.AgyCLI), "the slow agy catalog is still loading");
            File.WriteAllText(marker, "");
            await OrchestratorProtocolChecks.Wait(
                () => store.ModelOptions(DriverType.AgyCLI).FirstOrDefault()?.Id == "agy-catalog-fixture",
                what: "the slow agy catalog");
            await store.PrepareToQuit();
        }
        finally { OrchestratorProtocolChecks.TryDelete(root); }
    }

    /// RegressionChecks.testDriverEventContracts — the legacy minimal payload half, extended with the
    /// Swift resilient decoders' absent-field defaults (activeOrchestratorId "neon", maxAutoHops 3,
    /// room title "新任务", folderName = id, senderType .system, watchdog 60/3, usage roomTitle).
    [Check("Regression: legacy minimal payloads decode with the Swift defaults")]
    public static void LegacyMinimalPayloadsDecodeWithSwiftDefaults()
    {
        var root = OrchestratorProtocolChecks.NewFixtureDirectory();
        try
        {
            const string legacyStateJSON = """
            {
              "agents": [{"id": "neon", "name": "Neon", "handle": "neon", "driver": "agy_cli"}],
              "activeOrchestratorId": "neon",
              "rooms": [{
                "id": "11111111-1111-1111-1111-111111111111",
                "title": "Legacy Room",
                "folderName": "legacy-room",
                "messages": [{
                  "senderType": "agent",
                  "senderName": "Neon",
                  "content": "legacy hello"
                }]
              }]
            }
            """;
            File.WriteAllText(Paths.Append(root, "state.json"), legacyStateJSON);
            var minimalRoot = Paths.Append(root, "minimal-profile");
            Directory.CreateDirectory(minimalRoot);
            // A payload without the newer keys at all — every absent field takes the Swift fallback.
            File.WriteAllText(Paths.Append(minimalRoot, "state.json"), """
            {"rooms":[{"id":"22222222-2222-2222-2222-222222222222","messages":[{"content":"x"}],"watchdog":{}}]}
            """);
            File.WriteAllText(Paths.Append(root, "usage.json"), "[{}]");

            var repository = new CrewRepository(root);
            var loaded = repository.LoadState();
            Check.NotNull(loaded, "the legacy state decoded");
            Check.Equal(1, loaded!.Rooms.Count, "legacy rooms count");
            Check.Equal("legacy hello", loaded.Rooms[0].Messages.FirstOrDefault()?.Content, "legacy message");
            Check.Equal(3, loaded.MaxAutoHops, "absent maxAutoHops falls back to 3");

            var minimal = new CrewRepository(minimalRoot).LoadState();
            Check.NotNull(minimal, "the minimal payload decoded");
            Check.Equal("新任务", minimal!.Rooms[0].Title, "absent room title falls back to 新任务");
            Check.Equal("22222222-2222-2222-2222-222222222222".ToUpperInvariant(),
                minimal.Rooms[0].FolderName, "absent folderName falls back to the id");
            Check.Equal(MessageSenderType.System, minimal.Rooms[0].Messages[0].SenderType,
                "absent senderType falls back to system");
            Check.Equal(60, minimal.Rooms[0].Watchdog?.IntervalMinutes, "absent watchdog interval falls back to 60");
            Check.Equal(3, minimal.Rooms[0].Watchdog?.MaxRestarts, "absent watchdog maxRestarts falls back to 3");
            Check.Equal(15, minimal.Agents.Count, "absent agents fall back to the default roster");
            Check.Equal("neon", minimal.ActiveOrchestratorId, "absent activeOrchestratorId falls back to neon");

            var usage = repository.LoadUsage();
            Check.Equal(1, usage.Count, "the minimal usage entry decoded");
            Check.Equal("未命名任务", usage[0].RoomTitle, "absent roomTitle falls back to 未命名任务");
            Check.Equal(DriverType.CustomCLI, usage[0].Driver, "absent usage driver falls back to customCLI");
        }
        finally { OrchestratorProtocolChecks.TryDelete(root); }
    }

    /// RegressionChecks.testRoomWorkflow
    [Check("Regression: room workflow covers watchdog, todo dispatch, relay dedup and compression")]
    public static async Task RoomWorkflow()
    {
        var root = OrchestratorProtocolChecks.NewFixtureDirectory();
        try
        {
            var workspace = new WorkspaceManager(root);
            var store = new OrchestratorStore(workspace, new GalaxyRAGEngine(workspace.RootURL), CLIRunner.Shared,
                skipAutomaticDiscovery: true);
            await OrchestratorProtocolChecks.Wait(() => !store.IsLoadingData, what: "store load");
            var one = AgentConfig.DefaultRoster()[0] with
            {
                Id = "one", Handle = "one", Driver = DriverType.CustomCLI,
                CustomCommandTemplate = Utf8 + "Write-Output 请补充资料"
            };
            var two = one with { Id = "two", Handle = "two" };
            store.Agents = new ValueList<AgentConfig>([one, two]);
            store.ActiveOrchestratorId = one.Id;
            store.SelectPermissionMode(ExecutionPermissionMode.Safe);
            var a = store.CreateNewRoom("fixture A", customMemberIds: [one.Id, two.Id]);
            store.UpdateRoom(a.Id, stored => stored.HasAutoTitled = true);
            store.SendUserMessage("@one 汇总材料，@two 每隔1小时定时巡检");
            var proposal = store.PendingWatchdogProposal;
            Check.NotNull(proposal, "the natural-language watchdog request became a proposal");
            store.StopCurrentRoomRuns();
            var b = store.CreateNewRoom("fixture B", customMemberIds: [one.Id, two.Id]);
            store.UpdateRoom(b.Id, stored => stored.HasAutoTitled = true);
            Check.True(store.PendingWatchdogProposal == null, "the proposal stays with room A");
            store.ConfirmWatchdogProposal(proposal!);
            Check.True(store.Rooms.FirstOrDefault(room => room.Id == a.Id)?.Watchdog?.IsEnabled == true,
                "room A's watchdog is enabled");
            Check.True(store.CurrentRoom?.Watchdog == null, "room B has no watchdog");
            store.StopWatchdog(a.Id);
            var step = new TaskTodoItem { Title = "提交完整报告", Status = TodoItemStatus.InProgress, AssigneeHandle = one.Handle };
            store.UpdateRoom(b.Id, stored => stored.Todos = new ValueList<TaskTodoItem>([step]));
            store.SendUserMessage("@one 请先告诉我还有哪些资料需要提供");
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "status question");
            Check.True(store.CurrentRoom?.Todos?.SequenceEqual(new[] { step }) == true,
                "an unnumbered reply keeps the plan");
            store.Agents[0].CustomCommandTemplate =
                Utf8 + "Write-Output '[[TODO-DONE: " + CrewRepository.UUIDText(step.Id) + "]]'";
            store.DispatchTodoItem(step, b.Id);
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "todo dispatch");
            Check.Equal(step.Id, store.CurrentRoom?.Todos?.FirstOrDefault()?.Id, "the dispatched step id");
            Check.Equal(TodoItemStatus.Done, store.CurrentRoom?.Todos?.FirstOrDefault()?.Status, "the dispatched step is done");

            var c = store.CreateNewRoom("fixture C", customMemberIds: [one.Id, two.Id]);
            store.UpdateRoom(c.Id, stored => stored.HasAutoTitled = true);
            store.Agents[0].CustomCommandTemplate = Utf8
                + "Write-Output 'step 1 done'; Write-Output '[[NEXT: @two | finish step 2]]'";
            store.SendUserMessage("请分两步完成：\n1. 让 @one 起草初稿\n2. 让 @two 审校定稿");
            Check.Equal(2, store.CurrentRoom?.Todos?.Count ?? -1, "the numbered plan was created immediately");
            var secondStep = store.CurrentRoom?.Todos?.LastOrDefault();
            Check.NotNull(secondStep, "the second step");
            store.Agents[1].CustomCommandTemplate = Utf8
                + "Write-Output 'step 2 done'; Write-Output '[[TODO-DONE: " + CrewRepository.UUIDText(secondStep!.Id) + "]]'";
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "two-step relay");
            var twoReplies = (store.CurrentRoom?.Messages ?? []).Where(message => message.AgentId == two.Id).ToList();
            Check.Equal(1, twoReplies.Count, "the relayed member ran once (no re-run from the mention list)");
            // Dispatch starts step 1. Only step 2 has supplied an explicit completion.
            Check.True(store.CurrentRoom?.Todos?.Select(item => item.Status)
                    .SequenceEqual([TodoItemStatus.InProgress, TodoItemStatus.Done]) == true,
                "step statuses after the relay");
            store.DismissRoomTodos(c.Id);
            await Task.Delay(150);
            var clearedDiskTodo = await workspace.ReadWorkspaceTodoAsync(store.CurrentRoom!);
            Check.True(clearedDiskTodo == null, "the disk todo was deleted");
            store.DeleteRoom(c);
            store.SelectRoom(b.Id);

            store.UpdateRoom(b.Id, stored => stored.Messages = new ValueList<ChatMessage>(
                Enumerable.Range(0, 24).Select(index => new ChatMessage
                {
                    SenderType = MessageSenderType.User,
                    SenderName = "Tester",
                    Content = (index == 0 ? "EARLIEST_CONSTRAINT" : "") + string.Concat(Enumerable.Repeat("文x", 800))
                })));
            store.UpdateRoom(b.Id, stored => stored.CompressedUpToCount = -1);
            var initialMetrics = store.CurrentRoomContextMetrics;
            Check.Equal(24, initialMetrics.ActiveMessageCount, "the legacy negative cursor is clamped");
            Check.True(store.CurrentRoomContextMetrics.Equals(initialMetrics), "the metrics stay stable");
            store.UpdateRoom(b.Id, stored =>
                stored.Messages[1] = stored.Messages[1] with { Content = stored.Messages[1].Content + "补充了一个实际约束" });
            Check.True(store.CurrentRoomContextMetrics.EstimatedTokens > initialMetrics.EstimatedTokens,
                "an edited message is re-counted");
            store.UpdateRoom(b.Id, stored => stored.CompressedUpToCount = 24);
            store.UpdateRoom(b.Id, stored => stored.AgentSessions[one.Id] = "previous-session");
            store.Agents[0].CustomCommandTemplate = Utf8 + "Write-Output failed; exit 1";
            store.CompressCurrentRoomContext();
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "failed compression");
            Check.True(store.CurrentRoom?.VerifiedCompressionThrough == null, "a failed compression keeps the cursor");
            Check.Equal("previous-session", store.CurrentRoom?.AgentSessions.GetValueOrDefault(one.Id),
                "a failed compression keeps the sessions");
            store.Agents[0].CustomCommandTemplate = Utf8 + "$p = {{prompt}}; "
                + "if ($p -like '*EARLIEST_CONSTRAINT*') { Write-Output EARLIEST_CONSTRAINT } "
                + "else { Write-Output missing }";
            store.CompressCurrentRoomContext();
            await OrchestratorProtocolChecks.Wait(() => !store.AnyAgentBusyInCurrentRoom, seconds: 30, what: "compression");
            var brief = await workspace.ReadWorkspaceBriefAsync(store.CurrentRoom!);
            Check.Equal("EARLIEST_CONSTRAINT", brief, "the distilled brief");
            Check.Equal(24, store.CurrentRoom?.VerifiedCompressionThrough, "the verified cursor");
            Check.True(store.CurrentRoom?.AgentSessions.Count == 0, "sessions reset after compression");
            Check.True(store.UsageEntries.Any(entry => entry.Purpose == UsagePurpose.Compression && entry.UsageReported == false),
                "the compression turn was metered");
            await store.PrepareToQuit();
        }
        finally { OrchestratorProtocolChecks.TryDelete(root); }
    }
}
