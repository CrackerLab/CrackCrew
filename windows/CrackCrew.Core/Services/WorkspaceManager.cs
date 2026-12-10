namespace CrackCrew.Core;

/// <summary>
/// Provides room paths and coordinates independent persistence, file and checkpoint services.
/// </summary>
public sealed class WorkspaceManager
{
    public static readonly WorkspaceManager Shared = new();

    /// Swift `Notification.Name("CrackCrew.workspace.storageFailure")` — the C# core raises
    /// <see cref="CrewNotifications.StorageFailure"/> instead of posting a notification.
    public static readonly string StorageFailure = "CrackCrew.workspace.storageFailure";

    public string RootURL { get; }
    public string TasksRootURL { get; }
    public string SharedSkillsURL { get; }
    public string GlobalMemoryURL { get; }

    private readonly CrewPersistenceActor _persistence;
    private readonly RoomWorkspaceActor _roomWorkspace;
    private readonly WorkspaceHistoryActor _history;

    public sealed record StorageNotice(string? StateError, string? UsageError);

    public sealed record StartupData
    {
        public PersistedAppState? State { get; set; }
        public List<UsageLedgerEntry> Usage { get; set; } = [];
        public List<string> Errors { get; set; } = [];
        public string? ReadOnlyReason { get; set; }
    }

    public WorkspaceManager(string? rootOverride = null)
    {
        var home = Paths.Home;
        // WIN: Swift accepts an override that starts with "/" (a POSIX absolute path); on Windows an
        // absolute path is anything `Path.IsPathRooted` accepts, which covers the check runner's
        // CRACKCREW_DATA_ROOT fixture directories.
        var explicitRoot = rootOverride
            ?? (Environment.GetEnvironmentVariable("CRACKCREW_DATA_ROOT") is { } value && Path.IsPathRooted(value)
                ? value
                : null);
        var isolatedRoot = explicitRoot ?? TestRoot();
        var legacyRoot = Paths.Append(home, "GlassCrew");
        var targetRoot = isolatedRoot ?? Paths.Append(home, "CrackCrew");

        if (isolatedRoot is null && (Directory.Exists(legacyRoot) || File.Exists(legacyRoot))
            && !Directory.Exists(targetRoot) && !File.Exists(targetRoot))
        {
            try { Directory.Move(legacyRoot, targetRoot); } catch { }
        }

        RootURL = Paths.RealPath(targetRoot);
        TasksRootURL = Paths.Append(RootURL, "Tasks");
        SharedSkillsURL = Paths.Append(RootURL, "Skills");
        GlobalMemoryURL = Paths.Append(RootURL, "MEMORY.md");
        _persistence = new CrewPersistenceActor(RootURL);
        _history = new WorkspaceHistoryActor();
        _roomWorkspace = new RoomWorkspaceActor(
            RootURL, TasksRootURL, SharedSkillsURL, GlobalMemoryURL, _history);

        try { Directory.CreateDirectory(RootURL); } catch { }
    }

    // WIN: the check runner isolates the profile through CRACKCREW_DATA_ROOT, which replaces the
    // XCTest bundle detection below; the Swift testRoot() path never triggers on Windows.
    public static string? TestRoot() => null;

    public async Task<StartupData> LoadStartupData()
    {
        var data = await _persistence.LoadStartupData().ConfigureAwait(false);
        if (data.ReadOnlyReason is null)
        {
            try
            {
                await _roomWorkspace.PrepareProfile().ConfigureAwait(false);
            }
            catch (Exception error)
            {
                data.ReadOnlyReason = error.Message;
            }
        }
        return data;
    }

    public void SaveStateAsync(PersistedAppState state)
    {
        _persistence.ScheduleStateSave(state);
    }

    public void SaveUsageLedgerAsync(IReadOnlyList<UsageLedgerEntry> entries)
    {
        _persistence.ScheduleUsageSave(entries);
    }

    public void AppendUsageAsync(UsageLedgerEntry entry)
    {
        _persistence.ScheduleUsageAppend(entry);
    }

    public Task<List<string>> FlushPersistence()
        => _persistence.FlushPersistence();

    public Task<bool> FlushChatBeforeRunning()
        => _persistence.FlushChatBeforeRunning();

    public string ReadGlobalMemory()
        => RoomWorkspaceActor.ReadGlobalMemory(GlobalMemoryURL);

    public Task<string> ReadGlobalMemoryAsync()
        => _roomWorkspace.ReadGlobalMemory();

    public void SaveGlobalMemory(string text)
        => _roomWorkspace.ScheduleGlobalMemorySave(text);

    public Task SaveGlobalMemoryAsync(string text)
        => _roomWorkspace.SaveGlobalMemoryAsync(text);

    public List<string> ListSharedSkillNames()
        => RoomWorkspaceActor.ListSharedSkillNames(SharedSkillsURL);

    public Task<List<string>> ListSharedSkillNamesAsync()
        => _roomWorkspace.ListSharedSkillNames();

    public string RoomDirectory(TaskRoom room)
        => Paths.Append(TasksRootURL, room.FolderName);

    public static string? RelativePath(string file, string directory)
    {
        var prefix = directory.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
            + Path.DirectorySeparatorChar;
        if (file.StartsWith(prefix, StringComparison.Ordinal))
        {
            return file[prefix.Length..].Replace('\\', '/');
        }
        var resolvedPrefix = Paths.RealPath(directory) + Path.DirectorySeparatorChar;
        var resolvedPath = Paths.RealPath(file);
        if (!resolvedPath.HasPrefix(resolvedPrefix)) return null;
        // WIN: file-card and checkpoint paths are stored with `/` separators on both platforms.
        return resolvedPath[resolvedPrefix.Length..].Replace('\\', '/');
    }

    /// Pure in-memory folder name generator (<0.1ms, zero I/O).
    public string GenerateRoomFolderName()
    {
        var stamp = DateTime.Now.ToString("yyyyMMdd-HHmmss", System.Globalization.CultureInfo.InvariantCulture);
        var shortId = Guid.NewGuid().ToString("N")[..6];
        return $"{stamp}-{shortId}";
    }

    public void InitializeRoomFolderInBackground(string folderName, IReadOnlyList<AgentConfig> agents)
    {
        _roomWorkspace.ScheduleRoomInitialization(Paths.Append(TasksRootURL, folderName), agents);
    }

    public async Task<string> EnsureRoomReady(TaskRoom room, IReadOnlyList<AgentConfig> agents)
    {
        var dir = RoomDirectory(room);
        await _roomWorkspace.EnsureRoomReady(dir, agents).ConfigureAwait(false);
        return dir;
    }

    public Task SyncRoomInfrastructureAsync(string dir, IReadOnlyList<AgentConfig> agents)
        => _roomWorkspace.SyncRoomInfrastructureAsync(dir, agents);

    public void SyncRoomInfrastructure(string dir, IReadOnlyList<AgentConfig> agents)
        => _roomWorkspace.Synchronous(workspace =>
        {
            workspace.SyncRoomInfrastructure(dir, agents);
            return true;
        });

    public Task<string?> ReadWorkspaceBriefAsync(TaskRoom room, int? limit = 1600)
        => _roomWorkspace.ReadWorkspaceBriefAsync(RoomDirectory(room), limit);

    public Task<FileCardItem?> SaveWorkspaceBriefAsync(string text, TaskRoom room, string? previousText)
        => _roomWorkspace.SaveWorkspaceBriefAsync(text, RoomDirectory(room), previousText);

    public Task WriteWorkspaceTodoAsync(IReadOnlyList<TaskTodoItem> items, TaskRoom room)
        => _roomWorkspace.WriteWorkspaceTodoAsync(items, RoomDirectory(room));

    public Task DeleteWorkspaceTodoAsync(TaskRoom room)
        => _roomWorkspace.DeleteWorkspaceTodoAsync(RoomDirectory(room));

    public Task<List<TaskTodoItem>?> ReadWorkspaceTodoAsync(TaskRoom room)
        => _roomWorkspace.ReadWorkspaceTodoAsync(RoomDirectory(room));

    public Task<FileCardItem?> CopyAttachmentAsync(string sourceURL, TaskRoom room)
        => _roomWorkspace.CopyAttachmentAsync(sourceURL, RoomDirectory(room));

    public FileCardItem? CopyAttachment(string sourceURL, TaskRoom room)
    {
        var dir = RoomDirectory(room);
        return _roomWorkspace.Synchronous(workspace => workspace.CopyAttachment(sourceURL, dir));
    }

    public Task<ValueMap<string, DateTimeOffset>> SnapshotFileModificationDatesAsync(TaskRoom room)
        => _roomWorkspace.SnapshotFileModificationDatesAsync(RoomDirectory(room));

    public ValueMap<string, DateTimeOffset> SnapshotFileModificationDates(TaskRoom room)
    {
        var dir = RoomDirectory(room);
        return _roomWorkspace.Synchronous(workspace => workspace.SnapshotFileModificationDates(dir));
    }

    public Task<List<FileCardItem>> DetectChangedFilesAsync(TaskRoom room, IReadOnlyDictionary<string, DateTimeOffset> before)
        => _roomWorkspace.DetectChangedFilesAsync(RoomDirectory(room), before);

    public List<FileCardItem> DetectChangedFiles(TaskRoom room, IReadOnlyDictionary<string, DateTimeOffset> before)
    {
        var dir = RoomDirectory(room);
        return _roomWorkspace.Synchronous(workspace => workspace.DetectChangedFiles(dir, before));
    }

    public Task<List<string>> ListVisibleFilesAsync(TaskRoom room)
        => _roomWorkspace.ListVisibleFilesAsync(RoomDirectory(room));

    // MARK: - Workspace history

    public Task<WorkspaceHistory.Round> BeginRound(TaskRoom room)
        => _history.Perform(RoomDirectory(room), history => history.Begin());

    public sealed record FinishedRound(ValueList<WorkspaceHistory.Change> Changes, ValueList<FileCardItem> Cards);

    public Task<FinishedRound> FinishRound(WorkspaceHistory.Round round, TaskRoom room)
        => _history.Perform(RoomDirectory(room), history =>
        {
            var changes = history.Finish(round);
            var cards = changes.Select(change =>
            {
                if (change.IsDeletion) return null;
                if (Paths.Segments(change.Path).Any(segment => segment.HasPrefix("."))) return null;
                if (change.Path is "AGENTS.md" or "CLAUDE.md" or "GEMINI.md") return null;
                var url = Paths.Append(history.Directory, change.Path);
                var size = Paths.FileSize(url) ?? 0;
                return new FileCardItem
                {
                    FileName = Paths.FileName(url),
                    RelativePath = change.Path,
                    SizeBytes = size
                };
            }).OfType<FileCardItem>().ToList();
            cards.Sort((a, b) => string.CompareOrdinal(a.RelativePath, b.RelativePath));
            return new FinishedRound(new ValueList<WorkspaceHistory.Change>(changes), new ValueList<FileCardItem>(cards));
        });

    public async Task<bool> CreateSilentSnapshotAsync(TaskRoom room, string label)
    {
        try
        {
            await _history.Perform(RoomDirectory(room), history =>
            {
                history.PreserveRecoveryPoint(label);
                return true;
            }).ConfigureAwait(false);
            return true;
        }
        catch
        {
            return false;
        }
    }

    public Task<bool> CanUndoLastRoundAsync(TaskRoom room)
        => _history.Perform(RoomDirectory(room), history => history.HasUndo());

    public Task<WorkspaceHistory.UndoPreview?> PreviewLastRoundUndoAsync(TaskRoom room)
        => _history.Perform(RoomDirectory(room), history => history.UndoPreviewSnapshot());

    public Task<WorkspaceHistory.PendingUndo> ApplyCheckpointUndo(TaskRoom room, string expectedAfter)
        => _history.Perform(RoomDirectory(room), history => history.StartUndo(expectedAfter));

    public Task FinalizeCheckpointUndo(WorkspaceHistory.PendingUndo undo, TaskRoom room)
        => _history.Perform(RoomDirectory(room), history =>
        {
            history.CommitUndo(undo);
            return true;
        });

    public Task CompensateCheckpointUndo(WorkspaceHistory.PendingUndo undo, TaskRoom room)
        => _history.Perform(RoomDirectory(room), history =>
        {
            history.CompensateUndo(undo);
            return true;
        });

    public Task SaveUndoState(PersistedAppState state)
        => _persistence.SaveUndoState(state);

    public Task<List<string>> RecoverUndoTransactions(IReadOnlyList<TaskRoom> rooms)
        => _history.RecoverUndoTransactions(rooms.ToList(), TasksRootURL);
}
