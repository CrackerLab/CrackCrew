using System.Collections;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Ports of the storage / room-workspace / control-protocol checks: StorageDriverChecks.swift (the
/// two storage checks; the CLI driver checks belong to the CLIRunner port), the
/// WorkspaceCoordinationChecks, the environment-probe check that has a Windows counterpart, the
/// control-protocol parsing check, and the workspace / room / usage parts of RegressionChecks.swift.
/// </summary>
[Checks("Rooms")]
public static class RoomsChecks
{
    private static string NewFixtureDirectory()
    {
        var root = Path.Combine(Path.GetTempPath(), "crackcrew-rooms-" + Guid.NewGuid().ToString("N")[..12]);
        Directory.CreateDirectory(root);
        return root;
    }

    private static void TryDelete(string root)
    {
        try { Directory.Delete(root, true); } catch { }
    }

    /// The fixture JSON a Swift JSONEncoder would have written with `.iso8601` dates (the legacy
    /// `state.json` / `usage.json` files the repository imports).
    private static readonly JsonSerializerOptions LegacyWriterOptions = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        Converters =
        {
            new StrictEnumConverter<DriverType>(), new StrictEnumConverter<MessageSenderType>(),
            new StrictEnumConverter<UsagePurpose>(), new StrictEnumConverter<TodoItemStatus>(),
            new StrictEnumConverter<ExecutionPermissionMode>(), new StrictEnumConverter<AgentAccent>()
        }
    };

    private static PersistedAppState InitialState()
    {
        var room = new TaskRoom { Title = "Fixture", FolderName = "fixture" };
        room.Messages = [new ChatMessage { SenderType = MessageSenderType.User, SenderName = "User", Content = "Initial message" }];
        return new PersistedAppState
        {
            Agents = [],
            ActiveOrchestratorId = "neon",
            MaxAutoHops = 3,
            Rooms = [room],
            SelectedRoomId = room.Id
        };
    }

    private static (AgentConfig Author, AgentConfig Reviewer) Agents()
    {
        var author = AgentConfig.DefaultRoster()[0] with { Id = "author", Handle = "author", Driver = DriverType.CustomCLI };
        var reviewer = author with { Id = "reviewer", Handle = "reviewer" };
        return (author, reviewer);
    }

    /// OrchestratorProtocolsTests.parsesStructuredHandoffsWithoutExecutingQuotedExamples
    [Check("Rooms: parses structured handoffs without executing quoted examples")]
    public static void ParsesStructuredHandoffs()
    {
        const string response = "初稿已完成。\n[[NEXT: @reviewer | 核对报告]]";
        var (body, relay) = ControlProtocolParser.ParseRelayDirective(response);
        Check.Equal("初稿已完成。", body.Trim(), "body text");
        Check.Equal("reviewer", relay?.TargetHandle, "targetHandle");
        Check.Equal("核对报告", relay?.Instruction, "instruction");
        Check.True(ControlProtocolParser.ParseRelayDirective("> [[NEXT: @reviewer | 只做示例]]").Directive is null,
            "a quoted block line is not a directive");
        Check.True(ControlProtocolParser.ParseRelayDirective("~~~text\n[[NEXT: @reviewer | 示例]]\n~~~").Directive is null,
            "a closed fence is not a directive");
        Check.True(ControlProtocolParser.ParseRelayDirective("~~~text\n[[NEXT: @reviewer | 未结束的示例]]").Directive is null,
            "an open fence is not a directive");

        var (chat, steps) = ControlProtocolParser.ParseTodoBlock(
            "计划如下\n[[TODO]]\n- [x] 核对数据 | @reviewer\n- [ ] 归档 | @author\n[[/TODO]]");
        Check.True(chat.Contains("计划如下"), "the chat body survives");
        Check.False(chat.Contains("[[TODO]]"), "the todo block is stripped");
        Check.True(steps is not null && steps.Select(item => item.Status)
            .SequenceEqual(new[] { TodoItemStatus.Done, TodoItemStatus.Pending }), "todo statuses");
        Check.True(steps is not null && steps.Select(item => item.AssigneeHandle)
            .SequenceEqual(new[] { "reviewer", "author" }), "todo assignees");

        var (author, reviewer) = Agents();
        var mentioned = ControlProtocolParser.MentionedAgents(
            "@reviewer 和 @author，再请 @reviewer 看一遍", new[] { author, reviewer }, new[] { author });
        Check.True(mentioned.Select(agent => agent.Id).SequenceEqual(new[] { reviewer.Id, author.Id }),
            "mentions deduplicate and keep order");
        Check.True(ControlProtocolParser.MentionedAgents("@all", new[] { author, reviewer }, new[] { author })
            .Select(agent => agent.Id).SequenceEqual(new[] { author.Id }), "@all broadcasts");

        // Trailing [[NEXT]] + [[TODO-DONE]] must parse in either order, with blank lines, or on one line.
        var todoID = Guid.NewGuid();
        var nextBeforeDone = "已完成采购预算表。\n\n[[NEXT: @reviewer | 按 brief 起草执行清单 [x] 核验]]\n"
            + "[[TODO-DONE: " + CrewRepository.UUIDText(todoID) + "]]";
        var parsedA = ControlProtocolParser.ParseTrailingControls(nextBeforeDone, todoID);
        Check.Equal("已完成采购预算表。", parsedA.CleanedText, "cleaned text A");
        Check.True(parsedA.ExplicitlyCompleted, "explicitly completed A");
        Check.Equal("reviewer", parsedA.RelayDirective?.TargetHandle, "target handle A");
        Check.Equal("按 brief 起草执行清单 [x] 核验", parsedA.RelayDirective?.Instruction, "instruction A");

        var doneBeforeNext = "已完成清单。\n\n[[TODO-DONE：" + todoID.ToString("D").ToLowerInvariant() + "]]\n\n"
            + "[[NEXT: @author | 终稿审计]]";
        var parsedB = ControlProtocolParser.ParseTrailingControls(doneBeforeNext, todoID);
        Check.Equal("已完成清单。", parsedB.CleanedText, "cleaned text B");
        Check.True(parsedB.ExplicitlyCompleted, "explicitly completed B");
        Check.Equal("author", parsedB.RelayDirective?.TargetHandle, "target handle B");
        Check.Equal("终稿审计", parsedB.RelayDirective?.Instruction, "instruction B");

        var sameLine = "已完成。\n[[NEXT: @reviewer | 下一步]] [[TODO-DONE: " + CrewRepository.UUIDText(todoID) + "]]";
        var parsedC = ControlProtocolParser.ParseTrailingControls(sameLine, todoID);
        Check.Equal("已完成。", parsedC.CleanedText, "cleaned text C");
        Check.True(parsedC.ExplicitlyCompleted, "explicitly completed C");
        Check.Equal("reviewer", parsedC.RelayDirective?.TargetHandle, "target handle C");
        Check.Equal("下一步", parsedC.RelayDirective?.Instruction, "instruction C");

        var wrongID = ControlProtocolParser.ParseTrailingControls(
            "仅汇报。\n[[NEXT: @reviewer | 请继续]]\n[[TODO-DONE: " + CrewRepository.UUIDText(Guid.NewGuid()) + "]]",
            todoID);
        Check.False(wrongID.ExplicitlyCompleted, "a foreign todo id does not complete");
        Check.True(wrongID.RelayDirective is null, "a foreign todo id stops directive peeling");

        var fencedControls = "说明\n```text\n[[NEXT: @reviewer | 示例]]\n[[TODO-DONE: " + CrewRepository.UUIDText(todoID) + "]]\n```";
        var parsedFenced = ControlProtocolParser.ParseTrailingControls(fencedControls, todoID);
        Check.False(parsedFenced.ExplicitlyCompleted, "fenced controls are not executed");
        Check.True(parsedFenced.RelayDirective is null, "fenced controls are not relayed");
    }

    /// StorageDriverChecks.checkProfileLockAndRetries
    [Check("Rooms: the profile lock makes a second instance read-only and failed writes retry")]
    public static async Task CheckProfileLockAndRetries()
    {
        var root = NewFixtureDirectory();
        try
        {
            var profile = Paths.Append(root, "locked");
            var first = new WorkspaceManager(profile);
            var initial = await first.LoadStartupData();
            Check.Null(initial.ReadOnlyReason, "the first instance starts writable");
            var state = InitialState();
            first.SaveStateAsync(state);
            var initialErrors = await first.FlushPersistence();
            Check.True(initialErrors.Count == 0, "the initial flush reports no errors: " + string.Join("; ", initialErrors));

            var other = new WorkspaceManager(profile);
            var readOnly = await other.LoadStartupData();
            Check.True(readOnly.ReadOnlyReason is not null, "the second instance is read-only");
            Check.True(readOnly.State?.Rooms.FirstOrDefault()?.Messages.Select(message => message.Content)
                .SequenceEqual(new[] { "Initial message" }) == true, "the read-only state keeps the initial message");

            using (var fixture = new LocalSQLite(Paths.Append(profile, "crew.sqlite3")))
            {
                fixture.Run("""
                    CREATE TRIGGER test_write_failure BEFORE INSERT ON messages
                    BEGIN SELECT RAISE(FAIL, 'Fixture database failure'); END
                    """);
                state.Rooms[0].Messages.Add(new ChatMessage { SenderType = MessageSenderType.User, SenderName = "User", Content = "Pending" });
                first.SaveStateAsync(state);
                var writeFailed = await first.FlushPersistence();
                Check.True(writeFailed.Count > 0, "the failed insert is reported");
                fixture.Run("DROP TRIGGER test_write_failure");
                var retry = await first.FlushPersistence();
                Check.True(retry.Count == 0, "the queued write retries after the trigger is dropped: " + string.Join("; ", retry));
            }

            var repository = new CrewRepository(profile, readOnly: true);
            var persisted = repository.LoadState();
            Check.True(persisted?.Rooms.FirstOrDefault()?.Messages.Select(message => message.Content)
                .SequenceEqual(new[] { "Initial message", "Pending" }) == true, "both messages persisted");
        }
        finally { TryDelete(root); }
    }

    /// StorageDriverChecks.checkRevisionAndRecovery
    [Check("Rooms: revision conflicts are refused and corrupted rows recover")]
    public static void CheckRevisionAndRecovery()
    {
        var root = NewFixtureDirectory();
        try
        {
            var profile = Paths.Append(root, "recovery");
            Directory.CreateDirectory(profile);
            var first = new CrewRepository(profile);
            _ = first.LoadState();
            var state = InitialState();
            first.SaveState(state);
            var stale = new CrewRepository(profile);
            var previous = stale.LoadState();
            state.Rooms[0].Messages.Add(new ChatMessage { SenderType = MessageSenderType.Agent, SenderName = "Agent", Content = "Latest reply" });
            first.SaveState(state);
            Check.Throws<LocalSQLiteException>(() => stale.SaveState(previous!),
                "stale conversations must not replace committed chat data");

            using (var fixture = new LocalSQLite(Paths.Append(profile, "crew.sqlite3")))
            {
                fixture.Run("UPDATE rooms SET payload = ?",
                    SqlValue.Blob(System.Text.Encoding.UTF8.GetBytes("""{"title":"Fixture","folderName":"fixture"}""")));
                var restored = new CrewRepository(profile).LoadState();
                Check.True(restored?.Rooms.FirstOrDefault()?.Id == state.Rooms[0].Id,
                    "the room id survives a minimal payload");
                Check.Equal(2, restored?.Rooms.FirstOrDefault()?.Messages.Count ?? -1,
                    "messages survive the minimal room payload");
                fixture.Run("UPDATE messages SET payload = ? WHERE position = 1",
                    SqlValue.Blob(System.Text.Encoding.UTF8.GetBytes(
                        """{"senderType":"future-sender","content":"Fixture","senderName":"Fixture"}""")));
            }
            var repository = new CrewRepository(profile);
            var partial = repository.LoadState();
            Check.True(partial?.Rooms.FirstOrDefault()?.Messages.Select(message => message.Content)
                .SequenceEqual(new[] { "Initial message" }) == true, "the unreadable row is dropped");
            Check.True(repository.StateRecoveryMessage is not null, "the recovery message is reported");
            Check.Throws<LocalSQLiteException>(() => repository.SaveState(InitialState()),
                "unreadable rows pause saving instead of being replaced");
        }
        finally { TryDelete(root); }
    }

    /// RegressionChecks.testUsageAppendAndMigration
    [Check("Rooms: the usage ledger imports legacy JSON and appends idempotently")]
    public static void UsageAppendAndMigration()
    {
        var root = NewFixtureDirectory();
        try
        {
            var roomId = Guid.NewGuid();
            var old = Enumerable.Range(0, 10_000).Select(index => new UsageLedgerEntry
            {
                Timestamp = DateTimeOffset.FromUnixTimeSeconds(index),
                RoomId = roomId,
                RoomTitle = "room",
                AgentId = "agent",
                AgentName = "agent",
                Driver = DriverType.CustomCLI,
                ModelId = "fixture",
                Usage = new TokenUsageSnapshot { TotalTokens = 1 },
                DurationSeconds = 1,
            }).ToList();
            var legacyFile = Paths.Append(root, "usage.json");
            File.WriteAllBytes(legacyFile, JsonSerializer.SerializeToUtf8Bytes(old, LegacyWriterOptions));
            var legacyBytes = File.ReadAllBytes(legacyFile);

            var repo = new CrewRepository(root);
            Check.Equal(10_000, repo.LoadUsage().Count, "the legacy ledger is imported");
            var next = old[0] with { Id = Guid.NewGuid(), Purpose = UsagePurpose.Watchdog, UsageReported = false };
            repo.AppendUsage(next);
            repo.AppendUsage(next);
            var saved = new CrewRepository(root).LoadUsage();
            Check.Equal(10_001, saved.Count, "the second append is ignored");
            Check.Equal(old[0].Id, saved.FirstOrDefault()?.Id ?? Guid.Empty, "the first entry keeps its id");
            Check.Equal(UsagePurpose.Watchdog, saved.LastOrDefault()?.Purpose, "the appended purpose");
            Check.Equal(false, saved.LastOrDefault()?.UsageReported, "the appended usageReported");
            Check.True(File.ReadAllBytes(legacyFile).SequenceEqual(legacyBytes), "the legacy file stays untouched");
        }
        finally { TryDelete(root); }
    }

    /// RegressionChecks.testRepositoryImportsLegacyAndPersistsIncrementalUpdates
    [Check("Rooms: the repository imports a legacy profile and persists incremental updates")]
    public static void RepositoryImportsLegacyAndPersistsIncrementalUpdates()
    {
        var root = NewFixtureDirectory();
        try
        {
            var room = new TaskRoom { Title = "旧任务", FolderName = "legacy-room" };
            room.Messages = [new ChatMessage { SenderType = MessageSenderType.User, SenderName = "我", Content = "第一轮" }];
            room.AgentSessions["agent"] = "legacy-session";
            var state = new PersistedAppState
            {
                Agents = [],
                ActiveOrchestratorId = "agent",
                MaxAutoHops = 5,
                Rooms = [room],
                SelectedRoomId = room.Id,
            };
            var legacyFile = Paths.Append(root, "state.json");
            File.WriteAllBytes(legacyFile, JsonSerializer.SerializeToUtf8Bytes(state, LegacyWriterOptions));
            var legacyBytes = File.ReadAllBytes(legacyFile);

            var repo = new CrewRepository(root);
            Check.Equal("legacy-session",
                repo.LoadState()?.Rooms.FirstOrDefault()?.AgentSessions.GetValueOrDefault("agent"),
                "the legacy sessions are imported");
            Check.Equal(0, repo.LoadUsage().Count, "no usage entries yet");
            repo.SaveState(state);
            state.Rooms[0].Messages.Add(new ChatMessage
            {
                SenderType = MessageSenderType.Agent,
                AgentId = "agent",
                SenderName = "AI",
                Content = "第二轮"
            });
            repo.SaveState(state);

            var reopened = new CrewRepository(root);
            var loaded = reopened.LoadState();
            Check.NotNull(loaded, "the reopened repository loads state");
            Check.True(loaded.Rooms.Select(loadedRoom => loadedRoom.Id).SequenceEqual(new[] { room.Id }),
                "the room id is preserved");
            Check.True(loaded.Rooms[0].Messages.Select(message => message.Content)
                .SequenceEqual(new[] { "第一轮", "第二轮" }), "both rounds persisted");
            Check.True(File.ReadAllBytes(legacyFile).SequenceEqual(legacyBytes), "state.json stays untouched");
            reopened.SaveState(new PersistedAppState
            {
                Agents = [],
                ActiveOrchestratorId = "agent",
                MaxAutoHops = 5,
                Rooms = [],
            });
            Check.True(reopened.LoadState()?.Rooms.Count == 0, "deleted rooms stay deleted");
        }
        finally { TryDelete(root); }
    }

    /// RegressionChecks.testInfrastructureKeepsLocalSkillAndCustomInstructions
    [Check("Rooms: syncing infrastructure keeps a local skill and custom instructions")]
    public static void InfrastructureKeepsLocalSkillAndCustomInstructions()
    {
        var root = NewFixtureDirectory();
        try
        {
            var workspace = new WorkspaceManager(root);
            var room = new TaskRoom { Title = "本地技能", FolderName = "room" };
            var dir = workspace.RoomDirectory(room);
            var skill = Paths.Append(dir, ".agents", "skills", "local", "SKILL.md");
            Directory.CreateDirectory(Paths.Parent(skill));
            File.WriteAllText(skill, "local skill");
            var agents = Paths.Append(dir, "AGENTS.md");
            File.WriteAllText(agents, "custom instructions");
            workspace.SyncRoomInfrastructure(dir, []);
            workspace.SyncRoomInfrastructure(dir, []);
            Check.Equal("local skill", File.ReadAllText(skill), "the local skill is kept");
            Check.Equal("custom instructions", File.ReadAllText(agents), "custom instructions are kept");
        }
        finally { TryDelete(root); }
    }

    /// PerformanceChecks.testWorkspaceInventoryAndGalaxyLinks — the workspace inventory half (the
    /// Galaxy half lives in GalaxyChecks).
    [Check("Rooms: the workspace inventory tracks renames and nesting through its stamp cache")]
    public static async Task WorkspaceInventoryTracksRenamesAndNesting()
    {
        var root = NewFixtureDirectory();
        try
        {
            var workspace = new WorkspaceManager(root);
            var a = new TaskRoom { Title = "年度采购投标预算", FolderName = "room-a" };
            var b = new TaskRoom { Title = "年度采购投标预算", FolderName = "room-b" };
            foreach (var room in new[] { a, b })
            {
                var notes = Paths.Append(workspace.RoomDirectory(room), "notes");
                Directory.CreateDirectory(notes);
                File.WriteAllText(Paths.Append(notes, "BRIEF.md"), "采购预算 审核合同 procurement schedule common constraints");
            }
            var roomRoot = workspace.RoomDirectory(a);
            var previous = Paths.Append(roomRoot, "notes", "初稿.md");
            var renamed = Paths.Append(roomRoot, "notes", "正式稿.md");
            File.WriteAllText(previous, "hello");
            File.WriteAllText(Paths.Append(roomRoot, ".hidden"), "hidden");
            var expected = new[] { "notes/BRIEF.md", "notes/初稿.md" };
            Check.True((await workspace.ListVisibleFilesAsync(a)).SequenceEqual(expected), "the initial inventory");
            Check.True((await workspace.ListVisibleFilesAsync(a)).SequenceEqual(expected), "the cached inventory");

            var notesDir = Paths.Append(roomRoot, "notes");
            var stamp = Directory.GetLastWriteTimeUtc(notesDir);
            // WIN: NTFS records timestamps at coarse system-clock granularity; without a pause the
            // rename can land in the same tick as the cached scan and be invisible to the stamps the
            // macOS check distinguishes through lstat ctime.
            System.Threading.Thread.Sleep(50);
            File.Move(previous, renamed);
            // WIN: File.SetLastWriteTimeUtc cannot open a directory handle; Directory.* can.
            Directory.SetLastWriteTimeUtc(notesDir, stamp);
            Check.True((await workspace.ListVisibleFilesAsync(a)).SequenceEqual(new[] { "notes/BRIEF.md", "notes/正式稿.md" }),
                "the rename is visible despite the restored directory mtime");

            File.Delete(renamed);
            Directory.CreateDirectory(renamed);
            File.WriteAllText(Paths.Append(renamed, "产出.md"), "nested");
            Check.True((await workspace.ListVisibleFilesAsync(a)).SequenceEqual(new[] { "notes/BRIEF.md", "notes/正式稿.md/产出.md" }),
                "a nested file is visible");
        }
        finally { TryDelete(root); }
    }

    /// WorkspaceCoordinationChecks.defaultWorkspaceRootIsIsolatedDuringSwiftTest — adapted: the
    /// check runner isolates through CRACKCREW_DATA_ROOT instead of the XCTest detection.
    [Check("Rooms: the default workspace root follows the isolation override")]
    public static void DefaultWorkspaceRootIsIsolated()
    {
        Check.Null(WorkspaceManager.TestRoot(), "testRoot() stays inert on Windows");

        var overrideRoot = Environment.GetEnvironmentVariable("CRACKCREW_DATA_ROOT");
        if (overrideRoot is null || !Path.IsPathRooted(overrideRoot))
        {
            // Without the override the default root is the user's real profile; never touch it here.
            return;
        }
        var workspace = new WorkspaceManager();
        Check.True(WorkspaceManager.RelativePath(workspace.RootURL, Path.GetTempPath()) is not null,
            "the override root lives under the temp directory");
        Check.Equal(Paths.RealPath(overrideRoot), workspace.RootURL, "the override root is used verbatim");
        Check.True(Directory.Exists(workspace.RootURL), "the root directory exists");
    }

    /// WorkspaceCoordinationChecks.concurrentRoomSetupAndAttachmentsShareTheSameRoomCoordinator.
    /// The `git rev-parse` assertion needs the checkpoint engine's InitializeIfNeeded and fails
    /// while the WorkspaceHistory stub is in place — pending the history merge.
    [Check("Rooms: concurrent room setup and attachments share the same room coordinator")]
    public static async Task ConcurrentRoomSetupAndAttachments()
    {
        var root = NewFixtureDirectory();
        try
        {
            var workspace = new WorkspaceManager(root);
            var startup = await workspace.LoadStartupData();
            Check.Null(startup.ReadOnlyReason, "startup is writable");
            var room = new TaskRoom { Title = "Shared room fixture", FolderName = "room" };
            var source = Paths.Append(root, "shared.txt");
            const string attachment = "Shared fixture";
            await File.WriteAllTextAsync(source, attachment);
            var directory = workspace.RoomDirectory(room);

            workspace.InitializeRoomFolderInBackground(room.FolderName, []);
            workspace.InitializeRoomFolderInBackground(room.FolderName, []);
            var readiness = Task.Run(() => workspace.EnsureRoomReady(room, []));
            var infrastructure = workspace.SyncRoomInfrastructureAsync(directory, []);
            var installed = new List<FileCardItem>();
            var copies = new List<Task<FileCardItem?>>();
            for (var index = 0; index < 8; index++) copies.Add(workspace.CopyAttachmentAsync(source, room));
            var syncCopy = Task.Run(() => workspace.CopyAttachment(source, room));
            foreach (var card in await Task.WhenAll(copies))
            {
                if (card is { } value) installed.Add(value);
            }
            if (await syncCopy is { } syncCard) installed.Add(syncCard);
            await infrastructure;
            Check.Equal(directory, await readiness, "the room became ready");

            var head = await Subprocess.Run("git", ["rev-parse", "--verify", "HEAD"], static _ => { },
                directory: directory, timeout: TimeSpan.FromSeconds(60));
            Check.Equal(0, head.Status, "the checkpoint engine initialized a git repository");

            var ruleFile = Paths.Append(directory, "AGENTS.md");
            Check.True(File.ReadAllText(ruleFile).HasPrefix("# CrackCrew 协作规范"), "AGENTS.md was written");
            foreach (var name in new[] { "GEMINI.md", "CLAUDE.md" })
            {
                var link = Paths.Append(directory, name);
                var target = new FileInfo(link).LinkTarget;
                if (target is not null)
                {
                    Check.Equal(ruleFile, target, name + " links to the rule file");
                }
                else
                {
                    // WIN: without the symlink privilege the link falls back to a copy — the content
                    // must still mirror the rule file.
                    Check.Equal(File.ReadAllText(ruleFile), File.ReadAllText(link), name + " mirrors the rule file");
                }
            }

            var expected = new HashSet<string>(
                Enumerable.Range(2, 8).Select(index => $"attachments/shared-{index}.txt").Append("attachments/shared.txt"),
                StringComparer.Ordinal);
            Check.Equal(expected.Count, installed.Count, "all nine attachment copies landed");
            Check.True(installed.Select(card => card.RelativePath).ToHashSet(StringComparer.Ordinal).SetEquals(expected),
                "attachment relative paths");
            Check.True((await workspace.ListVisibleFilesAsync(room)).ToHashSet(StringComparer.Ordinal).SetEquals(expected),
                "visible files match the attachments");
            foreach (var card in installed)
            {
                Check.Equal(attachment, File.ReadAllText(Paths.Append(directory, card.RelativePath)),
                    "attachment content: " + card.RelativePath);
            }
        }
        finally { TryDelete(root); }
    }

    /// EnvironmentProbeChecks.testHostAgentEnvironmentIsRemovedFromChildProcesses — adapted: the
    /// child is `cmd.exe /c set` and the persisted-registry merge replaces the zsh profile probe.
    /// The two login-shell deadline checks (testShellEnvironmentReturnsAfterCompleteOutput /
    /// testShellEnvironmentHasTotalDeadline) have no Windows counterpart: there is no login shell.
    [Check("Rooms: host agent environment is removed from children and the resolved environment")]
    public static async Task HostAgentEnvironmentIsRemoved()
    {
        var root = NewFixtureDirectory();
        try
        {
            var hostKeys = new[]
            {
                "ANTIGRAVITY_AGENT", "ANTIGRAVITY_CONVERSATION_ID", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT",
                "CODEX_THREAD_ID", "CODEX_CI", "CODEX_SANDBOX"
            };
            var launchEnvironment = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (DictionaryEntry entry in Environment.GetEnvironmentVariables())
            {
                launchEnvironment[(string)entry.Key] = (string)entry.Value!;
            }
            var codexHome = Paths.Append(root, "codex-home");
            launchEnvironment["CODEX_HOME"] = codexHome;
            launchEnvironment["OPENAI_API_KEY"] = "fixture-key";
            launchEnvironment["HTTP_PROXY"] = "http://proxy.example.invalid:8080";
            foreach (var key in hostKeys) launchEnvironment[key] = "launcher-fixture";

            var output = new System.Text.StringBuilder();
            var result = await Subprocess.Run("cmd.exe", ["/d", "/c", "set"],
                data => { lock (output) output.Append(data.LenientUtf8()); },
                environment: launchEnvironment, timeout: TimeSpan.FromSeconds(30));
            Check.Equal(0, result.Status, "cmd /c set ran");
            var entries = output.ToString().Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            foreach (var key in hostKeys)
            {
                Check.False(entries.Any(entry => entry.StartsWith(key + "=", StringComparison.Ordinal)),
                    key + " was removed from the child environment");
            }
            Check.True(entries.Contains("CODEX_HOME=" + codexHome), "CODEX_HOME was forwarded");

            var resolved = EnvironmentResolver.BuildEnvironment(launchEnvironment);
            foreach (var key in hostKeys)
            {
                Check.False(resolved.ContainsKey(key), key + " was removed from the resolved environment");
            }
            Check.Equal(codexHome, resolved.GetValueOrDefault("CODEX_HOME"), "CODEX_HOME is kept");
            Check.Equal("http://proxy.example.invalid:8080", resolved.GetValueOrDefault("HTTP_PROXY"), "HTTP_PROXY is kept");
            Check.Equal("fixture-key", resolved.GetValueOrDefault("OPENAI_API_KEY"), "OPENAI_API_KEY is kept");
        }
        finally { TryDelete(root); }
    }
}
