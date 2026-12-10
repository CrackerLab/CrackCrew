using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Ports of RollbackChecks.swift. The three checkpoint-engine tests of that file
/// (testCheckpointGitIsolationAndRecovery, testCheckpointPathTypeAndPartialRecovery,
/// testCheckpointPreservesCaseOnlyRenames) exercise WorkspaceHistory directly and were already
/// ported with the history batch as the "History: …" checks in HistoryChecks.cs. The remaining
/// store-level test lives here.
/// WIN: the custom-CLI fixtures speak PowerShell instead of `/bin/zsh` (`/bin/rm` → Remove-Item,
/// `printf` → Write-Output), and fixture output is forced to UTF-8.
/// </summary>
[Checks("Rollback")]
public static class RollbackChecks
{
    /// RollbackChecks.testCheckpointCorrectConversation
    [Check("Rollback: a chat-turn undo removes exactly the checkpoint's conversation")]
    public static async Task CheckpointCorrectConversation()
    {
        var root = OrchestratorProtocolChecks.NewFixtureDirectory();
        try
        {
            var workspace = new WorkspaceManager(root);
            var store = new OrchestratorStore(workspace, new GalaxyRAGEngine(workspace.RootURL), CLIRunner.Shared,
                skipAutomaticDiscovery: true);
            await OrchestratorProtocolChecks.Wait(() => !store.IsLoadingData, what: "store load");
            var author = AgentConfig.DefaultRoster()[0] with
            {
                Id = "checkpoint-author", Handle = "checkpoint-author", Name = "Checkpoint Author",
                Driver = DriverType.CustomCLI,
                // A successful deletion-only round must preserve its ownership without a visible file card.
                CustomCommandTemplate = "Remove-Item report.md"
            };
            var reviewer = author with
            {
                Id = "checkpoint-reviewer", Handle = "checkpoint-reviewer", Name = "Checkpoint Reviewer",
                CustomCommandTemplate = "Write-Output 'Independent read-only reply'"
            };
            store.Agents = new ValueList<AgentConfig>([author, reviewer]);
            store.DefaultCrewIds = new ValueList<string>([author.Id, reviewer.Id]);
            store.ActiveOrchestratorId = author.Id;
            store.SelectPermissionMode(ExecutionPermissionMode.Auto);
            var room = store.CreateNewRoom("Checkpoint ownership fixture", customMemberIds: [author.Id, reviewer.Id]);
            store.UpdateRoom(room.Id, stored => stored.HasAutoTitled = true);
            var directory = await workspace.EnsureRoomReady(room, [author, reviewer]);
            var file = Paths.Append(directory, "report.md");
            File.WriteAllText(file, "original report");
            store.SendUserMessage("@checkpoint-author Delete this report");
            await WaitForCheckpoint("creating deletion checkpoint", store,
                () => !store.AnyAgentBusyInCurrentRoom && store.CanUndoCurrentRoom);
            var preview = store.CurrentCheckpointPreview;
            Check.NotNull(preview, "the deletion round left a preview");
            Check.Equal(author.Name, store.UndoAttributionName(preview!), "the deletion owns the chat turn");
            Check.False(store.CurrentRoom?.Messages.LastOrDefault()?.IsError ?? true, "the turn did not error");
            Check.False(File.Exists(file), "the report was deleted");

            store.SelectPermissionMode(ExecutionPermissionMode.Safe);
            store.SendUserMessage("@checkpoint-reviewer Independent question");
            await WaitForCheckpoint("finishing read-only review", store, () => !store.AnyAgentBusyInCurrentRoom);
            store.UndoLastRoundInCurrentRoom(preview: preview, includeChatTurn: true);
            await WaitForCheckpoint("finishing checkpoint recovery", store, () => !store.IsUndoingInCurrentRoom);
            Check.Equal("original report", File.ReadAllText(file), "the file came back");
            var messages = store.CurrentRoom!.Messages;
            Check.False(messages.Any(message => message.AgentId == author.Id || message.Content.Contains("Delete this report")),
                "the deleted author turn is gone");
            Check.True(messages.Any(message => message.AgentId == reviewer.Id && message.Content == "Independent read-only reply"),
                "the independent review reply stays");
            Check.True(messages.Any(message => message.Content == "@checkpoint-reviewer Independent question"),
                "the user message stays");

            var saved = await workspace.LoadStartupData();
            var savedRoom = saved.State?.Rooms.FirstOrDefault(candidate => candidate.Id == room.Id);
            Check.NotNull(savedRoom, "the saved state");
            Check.Equal(preview!.Files.After, savedRoom!.LastAppliedUndo, "the persisted undo receipt");
            Check.True(savedRoom.Messages.Any(message => message.AgentId == reviewer.Id), "the saved review reply");
            Check.False(savedRoom.Messages.Any(message => message.AgentId == author.Id), "the saved author turn is gone");
            await store.PrepareToQuit();
        }
        finally { OrchestratorProtocolChecks.TryDelete(root); }
    }

    private static async Task WaitForCheckpoint(string step, OrchestratorStore store, Func<bool> predicate)
    {
        var deadline = DateTimeOffset.UtcNow + TimeSpan.FromSeconds(30);
        while (!predicate() && DateTimeOffset.UtcNow < deadline)
        {
            await Task.Delay(25);
        }
        Check.True(predicate(), "Timed out " + step + ". "
            + (store.StorageReadOnlyError ?? store.StorageWriteError ?? store.ToastMessage
                ?? string.Join(" | ", store.CurrentRoom?.Messages.Select(message => message.Content) ?? [])));
    }
}
