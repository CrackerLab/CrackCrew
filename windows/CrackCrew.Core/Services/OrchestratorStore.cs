using System.Text.Json;

namespace CrackCrew.Core;

/// <summary>
/// OrchestratorStore.swift — the central group-chat store.
///
/// WIN: Swift confines every member of this class to the main actor; the port keeps the same
/// isolation with a private gate (<c>lock (_gate)</c>) around each short state access and hops the
/// Swift <c>Task { @MainActor in … }</c> blocks through <see cref="MainActor"/>. No await runs
/// inside the gate, so a long turn never blocks a UI read; reads that escape a method return value
/// copies of the rooms, matching Swift's value semantics.
/// </summary>
public sealed partial class OrchestratorStore : ObservableObject
{
    private bool _isLoadingData = true;
    public bool IsLoadingData { get => _isLoadingData; private set => SetProperty(ref _isLoadingData, value); }

    private string? _storageReadOnlyError;
    public string? StorageReadOnlyError { get => _storageReadOnlyError; private set => SetProperty(ref _storageReadOnlyError, value); }

    private string? _storageWriteError;
    public string? StorageWriteError { get => _storageWriteError; private set => SetProperty(ref _storageWriteError, value); }

    private string? _usageWriteError;
    public string? UsageWriteError { get => _usageWriteError; private set => SetProperty(ref _usageWriteError, value); }
    private string? _usageReadError;

    private bool _isQuitting;
    public bool CanModifyData => StorageReadOnlyError == null && StorageWriteError == null && !_isQuitting;

    private ValueList<AgentConfig> _agents = [];
    public ValueList<AgentConfig> Agents { get => _agents; set => SetProperty(ref _agents, value); }

    private ValueList<string> _defaultCrewIds = [];
    public ValueList<string> DefaultCrewIds { get => _defaultCrewIds; set => SetProperty(ref _defaultCrewIds, value); }

    private string _activeOrchestratorId = "neon";
    public string ActiveOrchestratorId { get => _activeOrchestratorId; set => SetProperty(ref _activeOrchestratorId, value); }

    private ExecutionPermissionMode _permissionMode = ExecutionPermissionMode.Auto;
    public ExecutionPermissionMode PermissionMode { get => _permissionMode; set => SetProperty(ref _permissionMode, value); }

    private int _maxAutoHops = 3;
    public int MaxAutoHops { get => _maxAutoHops; set => SetProperty(ref _maxAutoHops, value); }

    // Swift invalidates `contextMetricsCache` from the `rooms` didSet through copy-on-write identity.
    // WIN: the C# room list mutates in place, so CurrentRoomContextMetrics recomputes (a cheap linear
    // scan) instead of caching — identical values, no stale window.
    private List<TaskRoom> _rooms = [];
    public List<TaskRoom> Rooms
    {
        get => _rooms;
        set => SetProperty(ref _rooms, value);
    }

    private GalaxySnapshot _galaxySnapshot = new([], [], [], DateTimeOffset.MinValue);
    public GalaxySnapshot GalaxySnapshot { get => _galaxySnapshot; set => SetProperty(ref _galaxySnapshot, value); }

    private Guid? _selectedRoomId;
    public Guid? SelectedRoomId
    {
        get => _selectedRoomId;
        set
        {
            // Swift `didSet { if selectedRoomId != oldValue { refreshCanUndoForCurrentRoom() } }`.
            if (SetProperty(ref _selectedRoomId, value)) RefreshCanUndoForCurrentRoom();
        }
    }

    private readonly Dictionary<Guid, Dictionary<string, AgentRuntimeState>> _runtimeByRoom = new();
    /// The per-room runtime map; the store (and the views through it) treat it as read-only.
    public IReadOnlyDictionary<Guid, Dictionary<string, AgentRuntimeState>> RuntimeByRoom => _runtimeByRoom;
    public Dictionary<string, AgentRuntimeState> RuntimeStates => SelectedRoomId is { } id && _runtimeByRoom.TryGetValue(id, out var states)
        ? states
        : [];

    private readonly Dictionary<DriverType, DriverModelCatalog> _modelCatalogs = [];
    // Swift declares this `@Published var modelCatalogs` without `public`; the element type is internal.
    internal IReadOnlyDictionary<DriverType, DriverModelCatalog> ModelCatalogs => _modelCatalogs;
    internal readonly Dictionary<DriverType, Guid> ModelCatalogRequests = [];
    internal readonly Dictionary<DriverType, (Guid Request, DriverModelCatalog Catalog)> PendingModelCatalogs = [];

    private ValueList<UsageLedgerEntry> _usageEntries = [];
    public ValueList<UsageLedgerEntry> UsageEntries { get => _usageEntries; set => SetProperty(ref _usageEntries, value); }

    public sealed record CheckpointPreview(Guid RoomID, WorkspaceHistory.UndoPreview Files);

    internal enum UndoState { Queued, Applying }

    private CheckpointPreview? _checkpointPreview;
    // WIN: Swift declares `@Published var checkpointPreview: CheckpointPreview?` next to `struct
    // CheckpointPreview` — C# cannot have a property and a nested type with one name (CS0102), so
    // the stored property carries the `Value` suffix. The public surface (`CurrentCheckpointPreview`,
    // `UndoAttributionName(for:)`) keeps the Swift shape.
    internal CheckpointPreview? CheckpointPreviewValue { get => _checkpointPreview; set => SetProperty(ref _checkpointPreview, value); }

    private bool _isLoadingCheckpointPreview;
    public bool IsLoadingCheckpointPreview { get => _isLoadingCheckpointPreview; private set => SetProperty(ref _isLoadingCheckpointPreview, value); }

    private readonly Dictionary<Guid, UndoState> _undoStates = [];
    internal IReadOnlyDictionary<Guid, UndoState> UndoStates => _undoStates;
    internal bool IsSavingCheckpoint { get; set; }

    public CheckpointPreview? CurrentCheckpointPreview =>
        CheckpointPreviewValue?.RoomID == CurrentRoom?.Id ? CheckpointPreviewValue : null;
    public bool CanUndoCurrentRoom => CurrentCheckpointPreview != null;
    public bool IsUndoingInCurrentRoom => CurrentRoom is { } room && _undoStates.ContainsKey(room.Id);

    private readonly Dictionary<Guid, ActiveReviewState> _reviewsByRoom = [];
    public IReadOnlyDictionary<Guid, ActiveReviewState> ReviewsByRoom => _reviewsByRoom;

    private readonly HashSet<Guid> _compressingRoomIDs = [];
    public bool IsCompressingContext => SelectedRoomId is { } id && _compressingRoomIDs.Contains(id);

    private readonly Dictionary<Guid, PendingWatchdogProposal> _watchdogProposals = [];
    public IReadOnlyDictionary<Guid, PendingWatchdogProposal> WatchdogProposals => _watchdogProposals;
    public PendingWatchdogProposal? PendingWatchdogProposal => SelectedRoomId is { } id && _watchdogProposals.TryGetValue(id, out var proposal) ? proposal : null;

    private string? _toastMessage;
    public string? ToastMessage { get => _toastMessage; private set => SetProperty(ref _toastMessage, value); }

    private readonly HashSet<Guid> _occupiedRooms = [];
    private readonly Dictionary<string, ActiveRunHandle> _activeHandles = new(StringComparer.Ordinal); // key = "roomId-agentId"
    private readonly Dictionary<ConversationKey, PromptContextBuilder.Delivery> _deliveredContext = [];
    private readonly Dictionary<ConversationKey, AutomaticRelayFailures> _automaticRelayFailures = [];
    internal List<RoomJob> RoomJobs { get; } = [];
    internal readonly Dictionary<Guid, RoomJob> RunningJobs = [];
    internal readonly Dictionary<Guid, ActiveRunHandle> WatchdogChecks = [];
    internal readonly Dictionary<Guid, ActiveRunHandle> AutomaticTitles = [];
    private WorkspaceChangeMonitor? _workspaceMonitor;
    internal readonly Dictionary<string, int> ConfigurationRevisions = [];
    private readonly Dictionary<Guid, LiveChatMessage> _liveMessagesByID = [];

    private bool _isGalaxyRefreshing;
    public bool IsGalaxyRefreshing { get => _isGalaxyRefreshing; private set => SetProperty(ref _isGalaxyRefreshing, value); }
    private readonly HashSet<Guid> _pendingGalaxyRooms = [];
    private readonly HashSet<string> _pendingGalaxyPaths = [];
    private bool _pendingGalaxyFullRefresh;
    private bool _pendingGalaxyForcedRead;

    public WorkspaceManager Workspace { get; }
    public GalaxyRAGEngine Galaxy { get; }
    public AgentTurnRunning Runner { get; }
    public WatchdogService Watchdog { get; } = new();

    private Task? _persistDebounceTask;
    private CancellationTokenSource? _persistDebounceCancellation;
    private Task? _undoCheckTask;
    private CancellationTokenSource? _undoCheckCancellation;

    /// The isolation gate; every mutation/read below runs in a short `lock (_gate)` section.
    private readonly object _gate = new();

    /// Swift `liveMessage(for:)`.
    public LiveChatMessage? LiveMessageFor(Guid id) => _liveMessagesByID.TryGetValue(id, out var live) ? live : null;

    public OrchestratorStore()
        : this(WorkspaceManager.Shared, null, CLIRunner.Shared,
              Environment.GetEnvironmentVariable("CRACKCREW_SKIP_AUTOMATIC_DISCOVERY") == "1")
    {
    }

    public OrchestratorStore(WorkspaceManager workspace, GalaxyRAGEngine? galaxy = null,
        AgentTurnRunning? runner = null, bool skipAutomaticDiscovery = false)
    {
        Workspace = workspace;
        Galaxy = galaxy ?? new GalaxyRAGEngine(workspace.RootURL);
        Runner = runner ?? CLIRunner.Shared;
        if (!skipAutomaticDiscovery) EnvironmentResolver.Shared.WarmUpAsync();
        // Swift: `Task { @MainActor in … }` — the startup sequence hops to the main actor.
        _ = MainActor.Run(async () =>
        {
            var data = await workspace.LoadStartupData();
            var undoRecoveryErrors = data.ReadOnlyReason == null
                ? await workspace.RecoverUndoTransactions(data.State?.Rooms ?? [])
                : [];
            StorageReadOnlyError = data.ReadOnlyReason ?? (undoRecoveryErrors.Count == 0 ? null : string.Join("\n", undoRecoveryErrors));
            _usageReadError = data.Errors.Count == 0 ? null : string.Join("\n", data.Errors);
            UsageWriteError = _usageReadError;
            LoadOrBootstrap(data.State);
            UsageEntries = new ValueList<UsageLedgerEntry>(data.Usage);
            IsLoadingData = false;
            if (CanModifyData && data.Usage.Count > 0 && data.Errors.Count == 0)
            {
                workspace.SaveUsageLedgerAsync(data.Usage);
            }
            var startupErrors = new List<string>(data.Errors);
            startupErrors.AddRange(undoRecoveryErrors);
            if (startupErrors.Count > 0) ShowToast(string.Join("\n", startupErrors));
            if (!CanModifyData) return;
            RestoreActiveWatchdogs();
            RefreshCanUndoForCurrentRoom();
            RefreshGalaxyIndexInBackground();
            _workspaceMonitor = new WorkspaceChangeMonitor(workspace.RootURL, (paths, rescan) =>
            {
                _ = MainActor.Run(async () =>
                {
                    WorkspaceDidChange(paths, rescan);
                    await Task.CompletedTask;
                });
            });
            if (!skipAutomaticDiscovery)
            {
                RefreshModelCatalogsInBackground();
            }
        });
    }

    public TaskRoom? CurrentRoom
    {
        get
        {
            lock (_gate)
            {
                if (_selectedRoomId is not { } id) return _rooms.Count > 0 ? CopyRoom(_rooms[0]) : null;
                return _rooms.FirstOrDefault(room => room.Id == id) is { } room ? CopyRoom(room) : null;
            }
        }
    }

    internal int? CurrentRoomIndex
    {
        get
        {
            lock (_gate)
            {
                if (_selectedRoomId is not { } id) return null;
                var index = _rooms.FindIndex(room => room.Id == id);
                return index < 0 ? null : index;
            }
        }
    }

    internal List<AgentConfig> OrchestratorCandidates
    {
        get
        {
            var roomCrew = CurrentRoomMembers;
            return roomCrew.Count == 0 ? Agents.Where(agent => agent.IsEnabled).ToList() : roomCrew;
        }
    }

    public AgentConfig? ActiveOrchestrator => OrchestratorIn(CurrentRoom);

    internal AgentConfig? OrchestratorIn(TaskRoom? room)
    {
        var roomCrew = MembersIn(room);
        var match = roomCrew.FirstOrDefault(agent => agent.Id == ActiveOrchestratorId);
        if (match is not null) return match;
        return roomCrew.FirstOrDefault() ?? Agents.FirstOrDefault(agent => agent.IsEnabled);
    }

    /// Returns the active AI members in the currently selected room (per-room group roster).
    public List<AgentConfig> CurrentRoomMembers => MembersIn(CurrentRoom);

    public List<AgentConfig> MembersIn(TaskRoom? room)
    {
        var agents = Locked(() => Agents.ToList());
        var enabled = agents.Where(agent => agent.IsEnabled).ToList();
        var ids = room?.MemberIds;
        if (ids is null || ids.Count == 0)
        {
            var primary = enabled.Where(agent => !agent.IsFreePoolAgent).ToList();
            return primary.Count == 0 ? enabled : primary;
        }
        var filtered = ids.Select(id => enabled.FirstOrDefault(agent => agent.Id == id)).OfType<AgentConfig>().ToList();
        return filtered.Count == 0 ? enabled.Where(agent => !agent.IsFreePoolAgent).ToList() : filtered;
    }

    public List<AgentConfig> NonMembersIn(TaskRoom? room)
    {
        var inRoomIds = MembersIn(room).Select(agent => agent.Id).ToHashSet();
        return Locked(() => Agents).Where(agent => agent.IsEnabled && !inRoomIds.Contains(agent.Id)).ToList();
    }

    /// Swift `addMember(_:to:)` — read-modify-write of the stored room (Swift subscript writeback).
    public void AddMember(string agentId, Guid roomId)
    {
        var agent = Locked(() => Agents).FirstOrDefault(candidate => candidate.Id == agentId && candidate.IsEnabled);
        var room = LockedRoom(roomId);
        if (!CanModifyData || agent is null || room is null) return;
        var currentIds = MembersIn(room).Select(member => member.Id).ToList();
        if (currentIds.Contains(agentId)) return;
        currentIds.Add(agentId);
        MutateRoom(roomId, stored =>
        {
            stored.MemberIds = new ValueList<string>(currentIds);
            stored.Messages.Add(new ChatMessage
            {
                SenderType = MessageSenderType.System,
                AgentId = null,
                SenderName = "群成员",
                Content = $"已邀请 {agent.Name}（@{agent.Handle}）加入本群"
            });
            stored.UpdatedAt = Dates.Now;
        });
        SyncCurrentRoomRosterAsync(LockedRoom(roomId)!);
        PersistImmediatelyAsync();
    }

    /// Swift `removeMember(_:from:)`.
    public void RemoveMember(string agentId, Guid roomId)
    {
        var agent = Locked(() => Agents).FirstOrDefault(candidate => candidate.Id == agentId);
        var room = LockedRoom(roomId);
        if (!CanModifyData || agent is null || room is null) return;
        var currentIds = MembersIn(room).Select(member => member.Id).ToList();
        if (currentIds.Count <= 1)
        {
            ShowToast("每个任务群至少保留一位成员");
            return;
        }
        currentIds.RemoveAll(id => id == agentId);
        MutateRoom(roomId, stored =>
        {
            stored.MemberIds = new ValueList<string>(currentIds);
            if (ActiveOrchestratorId == agentId && currentIds.Count > 0)
            {
                ActiveOrchestratorId = currentIds[0];
            }
            stored.Messages.Add(new ChatMessage
            {
                SenderType = MessageSenderType.System,
                AgentId = null,
                SenderName = "群成员",
                Content = $"已将 {agent.Name} 移出本群"
            });
            stored.UpdatedAt = Dates.Now;
        });
        SyncCurrentRoomRosterAsync(LockedRoom(roomId)!);
        PersistImmediatelyAsync();
    }

    public void ToggleDefaultCrewMember(string agentId)
    {
        if (!CanModifyData) return;
        if (!DefaultCrewIds.Contains(agentId))
        {
            DefaultCrewIds.Add(agentId);
        }
        else
        {
            if (DefaultCrewIds.Count <= 1)
            {
                ShowToast("默认班底至少保留一位 AI");
                return;
            }
            DefaultCrewIds.RemoveAll(id => id == agentId);
        }
        PersistImmediatelyAsync();
    }

    private void SyncCurrentRoomRosterAsync(TaskRoom room)
    {
        var roster = MembersIn(room);
        EnqueueRoomJob(room.Id, canStop: false, userMessageID: null, work: async _ =>
        {
            var dir = await Workspace.EnsureRoomReady(room, roster);
            await Workspace.SyncRoomInfrastructureAsync(dir, roster);
        });
    }

    public bool AnyAgentBusyInCurrentRoom => CurrentRoom is { } room && IsRoomBusy(room.Id);

    public bool IsRoomBusy(Guid roomId)
    {
        lock (_gate)
        {
            if (_occupiedRooms.Contains(roomId) || _compressingRoomIDs.Contains(roomId)) return true;
            return _runtimeByRoom.TryGetValue(roomId, out var states)
                && states.Values.Any(state => state.IsBusy);
        }
    }

    /// Implicit review state scoped to the currently selected room (null when idle).
    public ActiveReviewState? CurrentRoomActiveReview =>
        SelectedRoomId is { } id && _reviewsByRoom.TryGetValue(id, out var review) ? review : null;

    public RoomContextMetrics CurrentRoomContextMetrics
    {
        get
        {
            var room = CurrentRoom;
            if (room is null) return new RoomContextMetrics { EstimatedTokens = 0, ActiveMessageCount = 0 };
            var startIdx = Math.Max(0, Math.Min(room.CompressedUpToCount ?? 0, room.Messages.Count));
            var estimated = 0;
            var messageCount = 0;
            for (var index = startIdx; index < room.Messages.Count; index++)
            {
                var message = room.Messages[index];
                if (message.SenderType == MessageSenderType.System) continue;
                estimated += EstimateTokens(message.Content);
                messageCount++;
            }
            // Account for brief & workspace baseline if compressed previously
            if ((room.CompressedUpToCount ?? 0) > 0)
            {
                estimated += 650;
            }
            return new RoomContextMetrics { EstimatedTokens = estimated, ActiveMessageCount = messageCount };
        }
    }

    private static int EstimateTokens(string text)
    {
        var cjkCount = 0;
        var otherCount = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            if (rune.Value is >= 0x4E00 and <= 0x9FFF) cjkCount++;
            else otherCount++;
        }
        return Text.Int(cjkCount * 1.15 + otherCount * 0.28);
    }

    // MARK: - Persistence & Bootstrap (Zero Synchronous Disk Writes on the main actor)

    internal void LoadOrBootstrap(PersistedAppState? saved)
    {
        if (saved is { } state)
        {
            Agents = state.Agents.Count == 0 ? new ValueList<AgentConfig>(AgentConfig.DefaultRoster()) : state.Agents;
            // Idempotently merge all built-in zero-cost OpenCode free members into existing rosters (never touches defaultCrewIds)
            var mergedAnyFree = false;
            foreach (var freeAgent in AgentConfig.BuiltInFreeRoster())
            {
                if (!Agents.Any(agent => agent.Id == freeAgent.Id
                    || (agent.Driver == DriverType.OpencodeCLI && agent.ModelId == freeAgent.ModelId)))
                {
                    Agents.Add(freeAgent);
                    mergedAnyFree = true;
                }
            }
            var primaryEnabledIds = new ValueList<string>(
                Agents.Where(agent => agent.IsEnabled && !agent.IsFreePoolAgent).Select(agent => agent.Id));
            DefaultCrewIds = state.DefaultCrewIds is { } crew && crew.Count > 0 ? crew : primaryEnabledIds;
            ActiveOrchestratorId = state.ActiveOrchestratorId;
            PermissionMode = state.PermissionMode ?? ExecutionPermissionMode.Auto;
            MaxAutoHops = Math.Max(1, state.MaxAutoHops);
            Rooms = state.Rooms.ToList();
            SelectedRoomId = state.SelectedRoomId is { } id && state.Rooms.Any(room => room.Id == id)
                ? id
                : state.Rooms.FirstOrDefault()?.Id;
            var interrupted = false;
            foreach (var stored in Rooms)
            {
                for (var messageIndex = 0; messageIndex < stored.Messages.Count; messageIndex++)
                {
                    if (!stored.Messages[messageIndex].IsStreaming) continue;
                    stored.Messages[messageIndex].IsStreaming = false;
                    stored.Messages[messageIndex].IsError = true;
                    stored.Messages[messageIndex].Content += "\n\n上次运行中断，已保留收到的内容。";
                    interrupted = true;
                }
            }
            if (mergedAnyFree || interrupted)
            {
                PersistImmediatelyAsync();
            }
        }
        else
        {
            Agents = new ValueList<AgentConfig>(AgentConfig.DefaultRoster());
            DefaultCrewIds = new ValueList<string>(
                Agents.Where(agent => agent.IsEnabled && !agent.IsFreePoolAgent).Select(agent => agent.Id));
            ActiveOrchestratorId = "neon";
            MaxAutoHops = 3;
        }

        if (Rooms.Count == 0 && CanModifyData)
        {
            CreateNewRoom("新任务");
        }
    }

    internal PersistedAppState MakePersistedSnapshot()
    {
        // Copy the rooms (rooms are reference types and `ValueList` mutates in place — Swift's `var
        // persistedRooms = rooms` was a value copy) so the live-message splice below can never read
        // or write the live room's list while a main-thread mutation is in flight.
        var persistedRooms = Locked(() => Rooms.Select(CopyRoom).ToList());
        List<KeyValuePair<Guid, LiveChatMessage>> liveSnapshot;
        lock (_gate)
        {
            liveSnapshot = [.. _liveMessagesByID];
        }
        foreach (var (id, live) in liveSnapshot)
        {
            var room = persistedRooms.FindIndex(candidate => candidate.Id == live.RoomId);
            if (room < 0) continue;
            var message = persistedRooms[room].Messages.FindLastIndex(candidate => candidate.Id == id);
            if (message < 0 || !persistedRooms[room].Messages[message].IsStreaming) continue;
            persistedRooms[room].Messages[message] = live.Message;
        }
        return new PersistedAppState
        {
            Agents = Agents,
            ActiveOrchestratorId = ActiveOrchestratorId,
            MaxAutoHops = MaxAutoHops,
            Rooms = new ValueList<TaskRoom>(persistedRooms),
            SelectedRoomId = SelectedRoomId,
            DefaultCrewIds = DefaultCrewIds,
            PermissionMode = PermissionMode
        };
    }

    public void SelectPermissionMode(ExecutionPermissionMode mode)
    {
        if (!CanModifyData) return;
        if (PermissionMode == mode) return;
        PermissionMode = mode;
        ScheduleDebouncedPersist(120);
        ShowToast($"已切换权限档位：{mode.ShortTitle()}（{mode.BadgeSubtitle()}）");
    }

    /// Total tokens consumed today (for the quiet sidebar badge next to "用量统计").
    public int TodayTotalTokens
    {
        get
        {
            var startOfDay = Dates.Now.StartOfDay();
            return UsageEntries
                .Where(entry => entry.Timestamp >= startOfDay)
                .Sum(entry => entry.Usage.EffectiveTotalTokens);
        }
    }

    internal void RecordUsageEntry(
        Guid roomId,
        string roomTitle,
        AgentConfig agent,
        string? resolvedModelId,
        TokenUsageSnapshot? usage,
        double durationSeconds,
        UsagePurpose purpose = UsagePurpose.Conversation)
    {
        var model = !string.IsNullOrEmpty(resolvedModelId)
            ? resolvedModelId!
            : EffectiveModelDisplay(agent).RawId;
        var entry = new UsageLedgerEntry
        {
            RoomId = roomId,
            RoomTitle = roomTitle,
            AgentId = agent.Id,
            AgentName = agent.Name,
            Driver = agent.Driver,
            ModelId = model.Length == 0 ? agent.Driver.ShortBadge() : model,
            Usage = usage ?? new TokenUsageSnapshot(),
            DurationSeconds = durationSeconds,
            IsFreePool = agent.IsFreePoolAgent,
            Purpose = purpose,
            UsageReported = usage != null
        };
        // Swift `usageEntries.append` publishes the array; the list is replaced so observers see it.
        UsageEntries = new ValueList<UsageLedgerEntry>([.. UsageEntries, entry]);
        Workspace.AppendUsageAsync(entry);
    }

    public void ClearUsageLedger()
    {
        if (!CanModifyData) return;
        UsageEntries = new ValueList<UsageLedgerEntry>();
        Workspace.SaveUsageLedgerAsync([]);
        ShowToast("已清空用量统计记录");
    }

    internal void ClearWorkspaceDedupCache(string agentId)
    {
        lock (_gate)
        {
            foreach (var key in _deliveredContext.Keys.Where(key => key.AgentID == agentId).ToList())
            {
                _deliveredContext.Remove(key);
            }
        }
    }

    internal void ClearWorkspaceDedupCache(Guid roomId)
    {
        lock (_gate)
        {
            foreach (var key in _deliveredContext.Keys.Where(key => key.RoomID == roomId).ToList())
            {
                _deliveredContext.Remove(key);
            }
        }
    }

    // MARK: - Implicit Floating Todo Board Actions

    internal void QueueTodoMirror(ValueList<TaskTodoItem>? todos, TaskRoom room)
    {
        EnqueueRoomJob(room.Id, canStop: false, userMessageID: null, work: async _ =>
        {
            var stored = LockedRoom(room.Id);
            if (stored is null || !NullableTodosEqual(stored.Todos, todos)) return;
            if (todos is { } plan && plan.Count > 0)
            {
                await Workspace.WriteWorkspaceTodoAsync(plan, room);
            }
            else
            {
                await Workspace.DeleteWorkspaceTodoAsync(room);
            }
            RefreshGalaxyIndexInBackground(roomId: room.Id);
        });
    }

    private static bool NullableTodosEqual(ValueList<TaskTodoItem>? left, ValueList<TaskTodoItem>? right)
    {
        if (left is null && right is null) return true;
        if (left is null || right is null) return false;
        return left.Equals(right);
    }

    public void ToggleTodoItemStatus(Guid itemId, Guid roomId)
    {
        if (!CanModifyData) return;
        var room = LockedRoom(roomId);
        if (room?.Todos is not { } list) return;
        var tIdx = list.FindIndex(item => item.Id == itemId);
        if (tIdx < 0) return;
        list[tIdx] = list[tIdx] with { Status = list[tIdx].Status == TodoItemStatus.Done ? TodoItemStatus.Pending : TodoItemStatus.Done };
        MutateRoom(roomId, stored => stored.Todos = new ValueList<TaskTodoItem>(list));
        var roomCopy = LockedRoom(roomId)!;
        PersistImmediatelyAsync();
        QueueTodoMirror(list, roomCopy);
    }

    public void DispatchTodoItem(TaskTodoItem item, Guid roomId)
    {
        if (!CanModifyData) return;
        if (SelectedRoomId != roomId) return;
        var room = LockedRoom(roomId);
        if (room?.Todos is not { } list) return;
        var tIdx = list.FindIndex(candidate => candidate.Id == item.Id);
        if (tIdx < 0) return;
        var target = list[tIdx].AssigneeHandle is { } handle ? FindAgentByHandle(handle) : null;
        target ??= ActiveOrchestrator;
        if (target is null) return;
        list[tIdx] = list[tIdx] with { Status = TodoItemStatus.InProgress };
        MutateRoom(roomId, stored => stored.Todos = new ValueList<TaskTodoItem>(list));
        QueueTodoMirror(list, LockedRoom(roomId)!);
        SendUserMessage($"@{target.Handle} 请执行当前任务进度板中的这一步：{list[tIdx].Title}",
            (item.Id, target));
    }

    public void DismissRoomTodos(Guid roomId)
    {
        if (!CanModifyData) return;
        var room = LockedRoom(roomId);
        if (room is null) return;
        MutateRoom(roomId, stored => stored.Todos = null);
        var roomCopy = LockedRoom(roomId)!;
        PersistImmediatelyAsync();
        EnqueueRoomJob(roomId, canStop: false, userMessageID: null, work: async _ =>
        {
            var stored = LockedRoom(roomId);
            if (stored?.Todos != null) return;
            await Workspace.DeleteWorkspaceTodoAsync(roomCopy);
            RefreshGalaxyIndexInBackground(roomId: roomId);
        });
    }

    public void RefreshGalaxyIndexInBackground(Guid? roomId = null, IReadOnlyCollection<string>? invalidating = null,
        bool forceFileRefresh = false)
    {
        if (StorageReadOnlyError != null) return;
        lock (_gate)
        {
            if (invalidating is not null) _pendingGalaxyPaths.UnionWith(invalidating);
            _pendingGalaxyForcedRead = _pendingGalaxyForcedRead || forceFileRefresh;
            if (roomId is { } id) _pendingGalaxyRooms.Add(id);
            else _pendingGalaxyFullRefresh = true;
            if (_isGalaxyRefreshing) return;
            _isGalaxyRefreshing = true;
        }
        _ = Task.Run(async () =>
        {
            var engine = Galaxy;
            if (GalaxySnapshot.IndexedAt == DateTimeOffset.MinValue)
            {
                var previous = await engine.CurrentSnapshotAsync();
                ApplyGalaxySnapshot(previous);
            }
            while (true)
            {
                bool fullRefresh;
                HashSet<Guid> changes;
                HashSet<string> paths;
                bool forceFileRead;
                // `try? await Task.sleep(for: .milliseconds(20))` — the drain window lets callers
                // coalesce before the rebuild starts, exactly like the Swift loop.
                await Task.Delay(20);
                lock (_gate)
                {
                    fullRefresh = _pendingGalaxyFullRefresh;
                    changes = [.. _pendingGalaxyRooms];
                    paths = [.. _pendingGalaxyPaths];
                    forceFileRead = _pendingGalaxyForcedRead;
                    _pendingGalaxyRooms.Clear();
                    _pendingGalaxyPaths.Clear();
                    _pendingGalaxyFullRefresh = false;
                    _pendingGalaxyForcedRead = false;
                    if (!fullRefresh && changes.Count == 0)
                    {
                        // The flag reset shares the drain lock. Resetting it in a separate lock after
                        // the loop lost any request that merged in between: the caller saw the flag
                        // up and returned, and no run was left to consume it.
                        _isGalaxyRefreshing = false;
                        break;
                    }
                }
                var snapshot = await engine.RebuildIndexAsync(Locked(() => Rooms.ToList()),
                    changedRoomIDs: fullRefresh ? null : changes,
                    invalidatedPaths: paths, forceFileRefresh: forceFileRead);
                ApplyGalaxySnapshot(snapshot);
            }
            RaiseChanged(nameof(IsGalaxyRefreshing));
        });
    }

    private void ApplyGalaxySnapshot(GalaxySnapshot snapshot)
    {
        lock (_gate)
        {
            if (!(snapshot.IndexedAt > _galaxySnapshot.IndexedAt)) return;
            var roomIDs = Rooms.Select(room => CrewRepository.UUIDText(room.Id)).ToHashSet(StringComparer.Ordinal);
            var nodes = new ValueList<GalaxyNode>(snapshot.Nodes
                .Where(node => node.RoomId is not { } roomNode || roomIDs.Contains(roomNode)));
            var ids = nodes.Select(node => node.Id).ToHashSet(StringComparer.Ordinal);
            var edges = new ValueList<GalaxyEdge>(snapshot.Edges
                .Where(edge => ids.Contains(edge.SourceId) && ids.Contains(edge.TargetId)));
            GalaxySnapshot = new GalaxySnapshot(nodes, edges, snapshot.Clusters, snapshot.IndexedAt);
        }
    }

    private void WorkspaceDidChange(List<string> paths, bool rescan)
    {
        if (rescan)
        {
            RefreshGalaxyIndexInBackground(forceFileRefresh: true);
            return;
        }
        Dictionary<string, Guid> roomByFolder;
        lock (_gate)
        {
            roomByFolder = Rooms
                .GroupBy(room => room.FolderName)
                .ToDictionary(group => group.Key, group => group.First().Id, StringComparer.Ordinal);
        }
        var affected = new Dictionary<Guid, HashSet<string>>();
        foreach (var path in paths)
        {
            var relative = WorkspaceManager.RelativePath(path, Workspace.RootURL);
            if (relative is null) continue;
            var components = relative.Split('/', StringSplitOptions.RemoveEmptyEntries);
            if (components.Length > 0 && components[0] == "Skills" || relative == "MEMORY.md")
            {
                RefreshGalaxyIndexInBackground(invalidating: [path]);
                continue;
            }
            if (components.Length < 2 || components[0] != "Tasks"
                || components.Skip(2).Any(segment => segment.StartsWith('.'))
                || (Array.IndexOf(["AGENTS.md", "CLAUDE.md", "GEMINI.md"], components[^1]) >= 0)
                || !roomByFolder.TryGetValue(components[1], out var roomId))
            {
                continue;
            }
            if (!affected.TryGetValue(roomId, out var bucket))
            {
                bucket = [];
                affected[roomId] = bucket;
            }
            bucket.Add(path);
        }
        foreach (var (id, invalidated) in affected) RefreshGalaxyIndexInBackground(roomId: id, invalidating: invalidated);
    }

    /// Non-blocking persistence (serialized on WorkspaceManager's background I/O queue).
    public void Persist()
    {
        ScheduleDebouncedPersist(60);
    }

    /// Debounced background persistence for rapid UI interactions (room/orchestrator switching).
    internal void ScheduleDebouncedPersist(int delayMs = 180)
    {
        if (StorageReadOnlyError != null || IsSavingCheckpoint) return;
        _persistDebounceCancellation?.Cancel();
        var cancellation = new CancellationTokenSource();
        _persistDebounceCancellation = cancellation;
        _persistDebounceTask = MainActor.Run(async () =>
        {
            if (delayMs > 0)
            {
                try { await Task.Delay(delayMs, cancellation.Token); }
                catch (TaskCanceledException) { return; }
            }
            if (cancellation.IsCancellationRequested || StorageReadOnlyError != null || IsSavingCheckpoint) return;
            Workspace.SaveStateAsync(MakePersistedSnapshot());
        });
    }

    internal void PersistImmediatelyAsync()
    {
        if (StorageReadOnlyError != null || IsSavingCheckpoint) return;
        _persistDebounceCancellation?.Cancel();
        Workspace.SaveStateAsync(MakePersistedSnapshot());
    }

    public void UpdateStorageStatus(WorkspaceManager.StorageNotice notice)
    {
        StorageWriteError = notice.StateError;
        UsageWriteError = notice.UsageError ?? _usageReadError;
        if (CanModifyData) ScheduleRoomJobs();
    }

    public Task<List<string>> FinishSaving()
    {
        if (!IsLoadingData) PersistImmediatelyAsync();
        return Workspace.FlushPersistence();
    }

    public async Task<List<string>> PrepareToQuit()
    {
        _isQuitting = true;
        RaiseChanged(nameof(CanModifyData));
        lock (_gate)
        {
            RoomJobs.Clear();
            foreach (var id in _undoStates.Where(pair => pair.Value != UndoState.Applying).Select(pair => pair.Key).ToList())
            {
                _undoStates.Remove(id);
            }
            foreach (var job in RunningJobs.Values) job.Chain.Cancelled = true;
            foreach (var handle in _activeHandles.Values) handle.Cancel();
            foreach (var handle in WatchdogChecks.Values) handle.Cancel();
            foreach (var handle in AutomaticTitles.Values) handle.Cancel();
        }
        Watchdog.StopAll();
        var deadline = DateTimeOffset.UtcNow + TimeSpan.FromSeconds(2);
        while (RunningJobs.Count > 0 && DateTimeOffset.UtcNow < deadline)
        {
            try { await Task.Delay(30); } catch (TaskCanceledException) { break; }
        }
        return await FinishSaving();
    }

    public void CancelQuit()
    {
        _isQuitting = false;
        RaiseChanged(nameof(CanModifyData));
        if (CanModifyData) RestoreActiveWatchdogs();
    }

    // MARK: - Room Management (<5ms Instant Switch & Creation)

    public TaskRoom CreateNewRoom(string title = "新任务", bool seedWelcome = false, IReadOnlyList<string>? customMemberIds = null)
    {
        // Pure in-memory room creation (<1ms); uses custom picked crew if provided, otherwise default crew (zero friction).
        var folderName = Workspace.GenerateRoomFolderName();
        var agentsSnapshot = Agents;
        var baseIds = customMemberIds ?? DefaultCrewIds;
        var initialIds = baseIds.Where(id => agentsSnapshot.Any(agent => agent.Id == id && agent.IsEnabled)).ToList();
        var memberIds = initialIds.Count == 0
            ? agentsSnapshot.Where(agent => agent.IsEnabled).Select(agent => agent.Id).ToList()
            : initialIds;
        var room = new TaskRoom { Title = title, FolderName = folderName, MemberIds = new ValueList<string>(memberIds) };
        if (!CanModifyData) return room;
        lock (_gate)
        {
            _rooms.Insert(0, room);
        }
        RaiseChanged(nameof(Rooms));
        SelectedRoomId = room.Id; // the Swift didSet refreshes the checkpoint preview

        var roomRoster = MembersIn(room);
        Workspace.InitializeRoomFolderInBackground(folderName, roomRoster);
        if (GalaxySnapshot.IndexedAt != DateTimeOffset.MinValue) RefreshGalaxyIndexInBackground(roomId: room.Id);
        ScheduleDebouncedPersist(120);
        return room;
    }

    public void SelectRoom(Guid roomId)
    {
        if (SelectedRoomId == roomId) return;
        SelectedRoomId = roomId;
        ScheduleDebouncedPersist(200);
    }

    public void DeleteRoom(TaskRoom room)
    {
        if (!CanModifyData) return;
        if (_undoStates.TryGetValue(room.Id, out var undo) && undo == UndoState.Applying)
        {
            ShowToast("检查点回退进行中，请在完成后删除任务。");
            return;
        }
        _undoStates.Remove(room.Id);
        _watchdogProposals.Remove(room.Id);
        Watchdog.Stop(room.Id);
        CancelAllRuns(room.Id, includeFileJobs: true);
        if (AutomaticTitles.Remove(room.Id, out var titleHandle)) titleHandle.Cancel();
        lock (_gate)
        {
            _runtimeByRoom.Remove(room.Id);
            _reviewsByRoom.Remove(room.Id);
            foreach (var key in _automaticRelayFailures.Keys.Where(key => key.RoomID == room.Id).ToList())
            {
                _automaticRelayFailures.Remove(key);
            }
            // Swift's deleteRoom also calls clearWorkspaceDedupCache(forRoomId:) — without it the
            // (roomId, agentId) keys of deleted rooms accumulate forever.
            foreach (var key in _deliveredContext.Keys.Where(key => key.RoomID == room.Id).ToList())
            {
                _deliveredContext.Remove(key);
            }
            _rooms.RemoveAll(candidate => candidate.Id == room.Id);
        }
        RaiseChanged(nameof(Rooms));
        if (_selectedRoomId == room.Id)
        {
            SelectedRoomId = Rooms.Count > 0 ? Rooms[0].Id : null; // the didSet refreshes the preview
        }
        if (Rooms.Count == 0)
        {
            CreateNewRoom("新任务");
        }
        // Immediately drop deleted room's stars & doc satellites from memory, then rebuild SQLite galaxy index
        var deletedIdStr = CrewRepository.UUIDText(room.Id);
        var remainingNodes = GalaxySnapshot.Nodes.Where(node => node.RoomId != deletedIdStr).ToList();
        var remainingIds = remainingNodes.Select(node => node.Id).ToHashSet(StringComparer.Ordinal);
        var remainingEdges = GalaxySnapshot.Edges
            .Where(edge => remainingIds.Contains(edge.SourceId) && remainingIds.Contains(edge.TargetId)).ToList();
        GalaxySnapshot = new GalaxySnapshot(
            new ValueList<GalaxyNode>(remainingNodes),
            new ValueList<GalaxyEdge>(remainingEdges),
            GalaxySnapshot.Clusters,
            Dates.Now);
        PersistImmediatelyAsync();
        RefreshGalaxyIndexInBackground(roomId: room.Id);
    }

    public void SelectOrchestrator(string agentId)
    {
        if (!CanModifyData) return;
        if (ActiveOrchestratorId == agentId) return;
        ActiveOrchestratorId = agentId;
        ScheduleDebouncedPersist(200);
    }

    public void OpenCurrentRoomFolder()
    {
        var room = CurrentRoom;
        if (room is null) return;
        if (!CanModifyData)
        {
            OpenInExplorer(Workspace.RoomDirectory(room));
            return;
        }
        var agentsSnapshot = Locked(() => Agents.ToList());
        _ = Task.Run(async () =>
        {
            var dir = await Workspace.EnsureRoomReady(room, agentsSnapshot);
            OpenInExplorer(dir);
        });
    }

    public void OpenSharedSkillsFolder()
    {
        OpenInExplorer(Workspace.SharedSkillsURL);
    }

    public void OpenWorkspaceRootFolder()
    {
        OpenInExplorer(Workspace.RootURL);
    }

    /// WIN: `NSWorkspace.shared.open(url)` — Explorer opens folders and files alike.
    private static void OpenInExplorer(string path)
    {
        try { System.Diagnostics.Process.Start("explorer.exe", "\"" + path + "\""); } catch { }
    }

    /// One-click context compression: asks the active orchestrator to distill key consensus into `notes/BRIEF.md`,
    /// resets stale CLI sessions so future turns run in a crisp, low-token context window.
    public void CompressCurrentRoomContext()
    {
        if (!CanModifyData) return;
        if (IsCompressingContext) return;
        var room = CurrentRoom;
        var orchestrator = ActiveOrchestrator;
        if (room is null || orchestrator is null) return;

        var roomId = room.Id;
        EnqueueRoomJob(roomId, canStop: true, userMessageID: null, work: async chain =>
        {
            var current = LockedRoom(roomId);
            if (current is null || chain.Cancelled) return;
            _compressingRoomIDs.Add(roomId);
            RaiseChanged(nameof(IsCompressingContext));
            try
            {
                var roomDir = await Workspace.EnsureRoomReady(current, MembersIn(current));
                var previousBrief = await Workspace.ReadWorkspaceBriefAsync(current, null);
                // Older versions could advance the cursor past messages that were never summarized.
                var verifiedBrief = previousBrief is { } digestSource && BriefDigest(digestSource) == current.VerifiedCompressionBrief;
                var start = Math.Min(Math.Max(0, verifiedBrief ? current.VerifiedCompressionThrough ?? 0 : 0), current.Messages.Count);
                var end = current.Messages.Count;
                for (var index = start; index < current.Messages.Count; index++)
                {
                    if (current.Messages[index].IsStreaming) { end = index; break; }
                }
                var messages = current.Messages.Skip(start).Take(end - start)
                    .Where(message => message.SenderType != MessageSenderType.System).ToList();
                if (messages.Count == 0)
                {
                    ShowToast("当前对话还没有可压缩的内容");
                    return;
                }
                var files = await Workspace.ListVisibleFilesAsync(current);
                var filesLine = string.Join(", ", files.Take(25));
                var handle = new ActiveRunHandle(orchestrator.Id, roomId);
                if (chain.Cancelled) return;
                var key = CrewRepository.UUIDText(roomId) + "-" + orchestrator.Id;
                lock (_gate) _activeHandles[key] = handle;
                SetRuntime(new AgentRuntimeState.Thinking(Dates.Now, "正在压缩对话上下文..."), orchestrator.Id, roomId);
                try
                {
                    var brief = previousBrief ?? "";
                    var batches = new ContextCompressionBatches(messages);
                    while (batches.Next() is { } part)
                    {
                        if (chain.Cancelled || handle.IsCancelled) return;
                        var prompt = $"""
                        请把此前摘要和本段群聊合并成一份共享任务摘要。保留用户约束、已定结论、关键文件路径、待办与未决事项。
                        如果当前片段没有与任务相关的新信息，保留此前摘要。按任务目标、已定结论、关键文件、待办与未决事项分节。
                        只输出摘要，控制在 600 字以内。

                        【此前摘要】
                        {brief}

                        【当前工作区文件】
                        {(filesLine.Length == 0 ? "（暂无）" : filesLine)}

                        【待压缩对话片段】
                        {part}
                        """;
                        var result = await Runner.Run(orchestrator, prompt, roomDir, null,
                            readOnly: true, handle: handle, onStreamDelta: static _ => { }, onActivity: static _ => { });
                        RecordUsageEntry(roomId, current.Title, orchestrator, result.ResolvedModel, result.Usage,
                            result.DurationSeconds, UsagePurpose.Compression);
                        var candidate = result.FinalText.Trim();
                        if (chain.Cancelled || handle.IsCancelled) return;
                        if (result.ErrorKind != RunnerErrorKind.None || candidate.Length == 0 || candidate.Length > 1600)
                        {
                            ShowToast("压缩失败：" + (result.ErrorMessage ?? "摘要为空或超过 1,600 字符，原会话已保留"));
                            return;
                        }
                        brief = candidate;
                    }

                    try
                    {
                        if (chain.Cancelled || handle.IsCancelled) return;
                        var checkpoint = await Workspace.BeginRound(current);
                        var briefCard = !chain.Cancelled && !handle.IsCancelled
                            ? await Workspace.SaveWorkspaceBriefAsync(brief, current, previousBrief)
                            : null;
                        _ = await Workspace.FinishRound(checkpoint, current);
                        if (briefCard is null)
                        {
                            if (!chain.Cancelled) ShowToast("未保存摘要。请检查任务简报是否在压缩期间被修改。");
                            return;
                        }
                        var idx = LockedRoomIndex(roomId);
                        if (idx is not { } roomIndex) return;
                        MutateRoom(roomId, stored =>
                        {
                            stored.AgentSessions.Clear();
                            stored.Messages.Add(new ChatMessage
                            {
                                SenderType = MessageSenderType.System,
                                SenderName = "上下文已精简",
                                Content = $"已将 {messages.Count} 条对话纳入共识摘要，后续回合将使用新会话。",
                                FileCards = new ValueList<FileCardItem>([briefCard])
                            });
                            stored.CompressedUpToCount = end;
                            stored.VerifiedCompressionThrough = end;
                            stored.VerifiedCompressionBrief = BriefDigest(brief);
                            stored.UpdatedAt = Dates.Now;
                        });
                        ClearWorkspaceDedupCache(roomId);
                        PersistImmediatelyAsync();
                        RefreshCanUndoForCurrentRoom();
                        RefreshGalaxyIndexInBackground(roomId: roomId);
                        ShowToast("上下文已压缩并重置会话");
                    }
                    catch (Exception error)
                    {
                        ShowToast(error.Message);
                    }
                }
                finally
                {
                    lock (_gate)
                    {
                        if (ReferenceEquals(_activeHandles.GetValueOrDefault(key), handle)) _activeHandles.Remove(key);
                    }
                    SetRuntime(AgentRuntimeState.Idle, orchestrator.Id, roomId);
                }
            }
            finally
            {
                _compressingRoomIDs.Remove(roomId);
                RaiseChanged(nameof(IsCompressingContext));
            }
        });
    }

    private static string BriefDigest(string brief) => Hashing.Sha256Hex(brief);

    public void OpenFileCard(FileCardItem card)
    {
        var room = CurrentRoom;
        if (room is null) return;
        var fileURL = Paths.Append(Workspace.RoomDirectory(room), card.RelativePath);
        OpenInExplorer(fileURL);
    }

    public void SaveGlobalMemoryAndSync(string text)
    {
        if (!CanModifyData) return;
        var room = CurrentRoom;
        var agentsSnapshot = Locked(() => Agents.ToList());
        _ = Task.Run(async () =>
        {
            await Workspace.SaveGlobalMemoryAsync(text);
            if (room is { } current)
            {
                var dir = await Workspace.EnsureRoomReady(current, agentsSnapshot);
                await Workspace.SyncRoomInfrastructureAsync(dir, agentsSnapshot);
            }
            await MainActor.Run(() =>
            {
                RefreshGalaxyIndexInBackground();
                ShowToast("全局记忆已保存并同步全员");
                return Task.CompletedTask;
            });
        });
    }

    // MARK: - Agent Roster Management (Hot-Plug New AI)

    public void SaveAgent(AgentConfig config)
    {
        if (!CanModifyData) return;
        var agents = Locked(() => Agents.ToList());
        var isNewAgent = !agents.Any(agent => agent.Id == config.Id);
        var idx = agents.FindIndex(agent => agent.Id == config.Id);
        if (idx >= 0)
        {
            var previous = agents[idx];
            agents[idx] = config;
            if (!previous.Equals(config))
            {
                ConfigurationRevisions[config.Id] = ConfigurationRevisions.GetValueOrDefault(config.Id) + 1;
                ClearWorkspaceDedupCache(config.Id);
                foreach (var stored in Rooms)
                {
                    stored.AgentSessions.Remove(config.Id);
                }
            }
            Agents = new ValueList<AgentConfig>(agents);
        }
        else
        {
            agents.Add(config);
            Agents = new ValueList<AgentConfig>(agents);
            if (config.IsEnabled && !DefaultCrewIds.Contains(config.Id))
            {
                DefaultCrewIds.Add(config.Id);
            }
        }
        if (isNewAgent && config.IsEnabled && CurrentRoomIndex is { } rIdx)
        {
            var currentIds = MembersIn(Rooms[rIdx]).Select(member => member.Id).ToList();
            if (!currentIds.Contains(config.Id))
            {
                currentIds.Add(config.Id);
                MutateRoom(Rooms[rIdx].Id, stored => stored.MemberIds = new ValueList<string>(currentIds));
            }
        }
        if (LockedRoom(CurrentRoom?.Id) is { } room)
        {
            SyncCurrentRoomRosterAsync(room);
        }
        PersistImmediatelyAsync();
        ShowToast($"已保存成员：{config.Name}");
    }

    public void DeleteAgent(string agentId)
    {
        if (!CanModifyData) return;
        if (Agents.Count <= 1)
        {
            ShowToast("至少保留一位 AI 同事");
            return;
        }
        ConfigurationRevisions[agentId] = ConfigurationRevisions.GetValueOrDefault(agentId) + 1;
        lock (_gate)
        {
            foreach (var key in _automaticRelayFailures.Keys.Where(key => key.AgentID == agentId).ToList())
            {
                _automaticRelayFailures.Remove(key);
            }
        }
        var agents = Locked(() => Agents.ToList());
        agents.RemoveAll(agent => agent.Id == agentId);
        Agents = new ValueList<AgentConfig>(agents);
        if (ActiveOrchestratorId == agentId)
        {
            ActiveOrchestratorId = OrchestratorCandidates.FirstOrDefault()?.Id ?? agents.FirstOrDefault()?.Id ?? "";
        }
        PersistImmediatelyAsync();
    }

    internal void ShowToast(string text)
    {
        ToastMessage = text;
        _ = Task.Run(async () =>
        {
            await Task.Delay(2800);
            await MainActor.Run(() =>
            {
                if (ToastMessage == text) ToastMessage = null;
                return Task.CompletedTask;
            });
        });
    }

    // MARK: - Room job scheduling (the Swift main-actor queue, serialized through the gate)

    internal void EnqueueRoomJob(Guid roomId, Func<RunChain, Task> work, bool canStop = true, Guid? userMessageID = null)
    {
        TaskRoom? room;
        lock (_gate)
        {
            room = _rooms.FirstOrDefault(candidate => candidate.Id == roomId);
        }
        if (!CanModifyData || room is null) return;
        var chain = new RunChain(MaxAutoHops, userMessageID,
            userMessageID is { } id ? room.Messages.FindLastIndex(message => message.Id == id) : null,
            OrchestratorIn(room)?.Id);
        lock (_gate)
        {
            RoomJobs.Add(new RoomJob(roomId, chain, canStop, work));
        }
        UpdateOccupiedRooms();
        ScheduleRoomJobs();
    }

    private void ScheduleRoomJobs()
    {
        while (true)
        {
            RoomJob? job = null;
            lock (_gate)
            {
                if (!CanModifyData) return;
                if (RunningJobs.Count >= 2) return;
                var index = RoomJobs.FindIndex(candidate => !RunningJobs.ContainsKey(candidate.RoomId));
                if (index < 0) return;
                job = RoomJobs[index];
                RoomJobs.RemoveAt(index);
                RunningJobs[job.RoomId] = job;
            }
            // Swift runs the job on the main actor (`Task { … }` from a main-actor method): the turn
            // mutates rooms while views read them, so it must not run on a pool thread.
            _ = Task.Run(async () =>
            {
                try
                {
                    await MainActor.Run(async () =>
                    {
                        if (!job.Chain.Cancelled)
                        {
                            try { await job.Run(job.Chain); }
                            catch
                            {
                                // Swift: an escaping error would crash the Task; the store treats the turn as finished.
                            }
                        }
                        lock (_gate) RunningJobs.Remove(job.RoomId);
                        UpdateOccupiedRooms();
                        ScheduleRoomJobs();
                    });
                }
                catch
                {
                    // The job is responsible for its own errors; the queue simply moves on.
                }
            });
        }
    }

    internal void UpdateOccupiedRooms()
    {
        lock (_gate)
        {
            var busy = new HashSet<Guid>(
                RunningJobs.Values.Where(job => job.CanStop).Select(job => job.RoomId)
                    .Concat(RoomJobs.Where(job => job.CanStop).Select(job => job.RoomId))
                    .Concat(WatchdogChecks.Keys));
            if (!_occupiedRooms.SetEquals(busy))
            {
                _occupiedRooms.Clear();
                _occupiedRooms.UnionWith(busy);
            }
        }
    }

    internal void SetRuntime(AgentRuntimeState value, string agentId, Guid roomId)
    {
        lock (_gate)
        {
            if (!Rooms.Any(room => room.Id == roomId)) return;
            if (!_runtimeByRoom.TryGetValue(roomId, out var states))
            {
                states = [];
                _runtimeByRoom[roomId] = states;
            }
            if (states.TryGetValue(agentId, out var current)
                && EqualityComparer<AgentRuntimeState>.Default.Equals(current, value))
            {
                return;
            }
            states[agentId] = value;
        }
        RaiseChanged(nameof(RuntimeByRoom));
        RaiseChanged(nameof(RuntimeStates));
    }

    /// Swift `rooms[idx].field = value` writeback for callers outside the store (views, checks).
    public void UpdateRoom(Guid roomId, Action<TaskRoom> mutate) => MutateRoom(roomId, mutate);

    /// Read-modify-write of one stored room (Swift `rooms[idx].field = value` writeback).
    internal void MutateRoom(Guid roomId, Action<TaskRoom> mutate)
    {
        lock (_gate)
        {
            var index = _rooms.FindIndex(candidate => candidate.Id == roomId);
            if (index < 0) return;
            mutate(_rooms[index]);
        }
        RaiseChanged(nameof(Rooms));
    }

    internal TaskRoom? LockedRoom(Guid? roomId)
    {
        lock (_gate)
        {
            if (roomId is not { } id) return null;
            return _rooms.FirstOrDefault(room => room.Id == id) is { } room ? CopyRoom(room) : null;
        }
    }

    internal int? LockedRoomIndex(Guid roomId)
    {
        lock (_gate)
        {
            var index = _rooms.FindIndex(room => room.Id == roomId);
            return index < 0 ? null : index;
        }
    }

    private T Locked<T>(Func<T> read)
    {
        lock (_gate) return read();
    }

    /// Swift returns room structs by value at every call boundary; the C# reads hand out copies so a
    /// retained snapshot never observes later mutations.
    internal static TaskRoom CopyRoom(TaskRoom room) => room with
    {
        Messages = new ValueList<ChatMessage>(room.Messages.Select(message => message with
        {
            Activities = new ValueList<ToolActivity>(message.Activities),
            FileCards = new ValueList<FileCardItem>(message.FileCards),
            WorkspaceChanges = message.WorkspaceChanges is null ? null : new ValueList<ReviewFileChange>(message.WorkspaceChanges),
        })),
        AgentSessions = new ValueMap<string, string>(room.AgentSessions),
        MemberIds = room.MemberIds is null ? null : new ValueList<string>(room.MemberIds),
        Todos = room.Todos is null ? null : new ValueList<TaskTodoItem>(room.Todos),
        CheckpointTurns = room.CheckpointTurns is null ? null : new ValueMap<Guid, CheckpointChatTurn>(
            room.CheckpointTurns.Select(pair => KeyValuePair.Create(pair.Key, pair.Value with
            {
                TodosBefore = pair.Value.TodosBefore is null ? null : new ValueList<TaskTodoItem>(pair.Value.TodosBefore),
                TodosAfter = pair.Value.TodosAfter is null ? null : new ValueList<TaskTodoItem>(pair.Value.TodosAfter),
            }))),
    };

    // MARK: - Supporting types

    internal sealed class RunChain(int maxHops, Guid? userMessageID, int? userMessageIndex, string? orchestratorID)
    {
        public int MaxHops { get; } = maxHops;
        public Guid? UserMessageID { get; } = userMessageID;
        public int? UserMessageIndex { get; } = userMessageIndex;
        public string? OrchestratorID { get; } = orchestratorID;
        public int Hops { get; set; }
        public volatile bool Cancelled;
        public HashSet<string> VisitedAgentIds { get; } = new(StringComparer.Ordinal);

        public int? LocateUserMessage(IReadOnlyList<ChatMessage> messages)
        {
            if (UserMessageID is not { } id) return null;
            if (UserMessageIndex is { } index && index >= 0 && index < messages.Count && messages[index].Id == id)
            {
                return index;
            }
            for (var position = messages.Count - 1; position >= 0; position--)
            {
                if (messages[position].Id == id) return position;
            }
            return null;
        }
    }

    internal readonly record struct ConversationKey(Guid RoomID, string AgentID);

    internal sealed record RoomJob(Guid RoomId, RunChain Chain, bool CanStop, Func<RunChain, Task> Run);
}
