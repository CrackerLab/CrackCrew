namespace CrackCrew.Core;

/// <summary>OrchestratorStore+Checkpoints.swift — the checkpoint preview, attachment cards and the
/// undo pipeline.</summary>
public sealed partial class OrchestratorStore
{
    public void RefreshCanUndoForCurrentRoom()
    {
        _undoCheckCancellation?.Cancel();
        var room = CurrentRoom;
        if (room is null)
        {
            CheckpointPreviewValue = null;
            IsLoadingCheckpointPreview = false;
            return;
        }
        IsLoadingCheckpointPreview = true;
        var targetRoomId = room.Id;
        var cancellation = new CancellationTokenSource();
        _undoCheckCancellation = cancellation;
        _undoCheckTask = MainActor.Run(async () =>
        {
            // `try? await previewLastRoundUndoAsync` — a checkpoint engine failure means "no preview".
            WorkspaceHistory.UndoPreview? files = null;
            try { files = await Workspace.PreviewLastRoundUndoAsync(room); } catch { }
            if (cancellation.IsCancellationRequested || CurrentRoom?.Id != targetRoomId) return;
            CheckpointPreviewValue = files is { } preview ? new CheckpointPreview(targetRoomId, preview) : null;
            IsLoadingCheckpointPreview = false;
        });
    }

    public string? UndoAttributionName(CheckpointPreview preview)
    {
        var room = CurrentRoom;
        if (room is null || room.Id != preview.RoomID) return null;
        var turn = CheckpointTurn(preview.Files, room);
        if (turn is null) return null;
        return room.Messages.LastOrDefault(message =>
            message.Id == turn.ReplyID && message.SenderType == MessageSenderType.Agent && !message.IsStreaming)?.SenderName;
    }

    internal static CheckpointChatTurn? CheckpointTurn(WorkspaceHistory.UndoPreview preview, TaskRoom room)
        => preview.RoundID is { } id && room.CheckpointTurns is { } turns && turns.TryGetValue(id, out var turn) ? turn : null;

    // MARK: - File Drag & Drop + Async Undo Snapshot

    /// Swift `attachFiles(_ urls:roomId:)`; URLs are plain paths on Windows.
    public void AttachFiles(IReadOnlyList<string> urls, Guid? roomId = null)
    {
        if (!CanModifyData || urls.Count == 0) return;
        var target = roomId ?? CurrentRoom?.Id;
        var room = LockedRoom(target);
        if (room is null) return;
        var attachedRoomId = room.Id;
        var agentsSnapshot = Locked(() => Agents.ToList());

        EnqueueRoomJob(room.Id, canStop: false, userMessageID: null, work: async chain =>
        {
            _ = await Workspace.EnsureRoomReady(room, agentsSnapshot);
            var cards = new List<FileCardItem>();
            foreach (var url in urls)
            {
                if (await Workspace.CopyAttachmentAsync(url, room) is { } card)
                {
                    cards.Add(card);
                }
            }
            if (cards.Count == 0) return;

            await MainActor.Run(() =>
            {
                var names = string.Join("、", cards.Select(card => card.FileName));
                MutateRoom(attachedRoomId, stored =>
                {
                    stored.Messages.Add(new ChatMessage
                    {
                        SenderType = MessageSenderType.System,
                        AgentId = null,
                        SenderName = "共享文件",
                        Content = $"已放入当前任务共享区：{names}",
                        FileCards = new ValueList<FileCardItem>(cards)
                    });
                    stored.UpdatedAt = Dates.Now;
                });
                PersistImmediatelyAsync();
                RefreshGalaxyIndexInBackground(roomId: attachedRoomId);
                return Task.CompletedTask;
            });

            _ = await Workspace.CreateSilentSnapshotAsync(room, "attach files");
            await MainActor.Run(() =>
            {
                RefreshCanUndoForCurrentRoom();
                return Task.CompletedTask;
            });
        });
    }

    public void UndoLastRoundInCurrentRoom(CheckpointPreview? preview = null, bool includeChatTurn = false)
    {
        if (!CanModifyData || _undoStates.Count > 0) return;
        var room = CurrentRoom;
        if (room is null) return;
        var chosen = preview ?? CurrentCheckpointPreview;
        if (chosen is not { } activePreview || activePreview.RoomID != room.Id) return;
        if (includeChatTurn && UndoAttributionName(activePreview) == null)
        {
            ShowToast("这个检查点只能恢复文件。");
            return;
        }
        var roomId = room.Id;
        _undoStates[roomId] = UndoState.Queued;
        ShowToast(includeChatTurn ? "正在回退文件与本轮对话…" : "正在撤回上一轮文件改动…");

        EnqueueRoomJob(roomId, canStop: false, userMessageID: null, work: async chain =>
        {
            if (_undoStates.GetValueOrDefault(roomId) != UndoState.Queued) return;
            _undoStates[roomId] = UndoState.Applying;
            try
            {
                var current = LockedRoom(roomId);
                if (current is null) return;
                var turn = CheckpointTurn(activePreview.Files, current);
                if (includeChatTurn)
                {
                    var stillPresent = turn is { } present && current.Messages.Any(message =>
                        message.Id == present.ReplyID && message.SenderType == MessageSenderType.Agent && !message.IsStreaming);
                    if (!stillPresent) throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.StalePreview);
                }
                var undo = await Workspace.ApplyCheckpointUndo(current, activePreview.Files.After);
                var changes = undo.Preview.Changes;
                var todoFileChanged = changes.Any(change => change.Path == "notes/TODO.md");
                var diskTodos = todoFileChanged ? await Workspace.ReadWorkspaceTodoAsync(current) : null;
                var idx = LockedRoomIndex(roomId);
                if (idx is null) throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.PendingRecovery);
                var original = LockedRoom(roomId)!;
                string? actor = null;
                if (includeChatTurn && turn is { } knownTurn)
                {
                    actor = original.Messages.FirstOrDefault(message => message.Id == knownTurn.ReplyID)?.SenderName;
                }
                var summaryText = FormatUndoSummary(changes);
                var notice = actor is { } who
                    ? $"已回退检查点（撤回 {who} 的本轮对话与文件改动）：{summaryText}"
                    : $"已撤回上一轮文件改动：{summaryText}";
                var message = new ChatMessage
                {
                    SenderType = MessageSenderType.System,
                    AgentId = null,
                    SenderName = "检查点回退",
                    Content = notice,
                    Timestamp = Dates.Now
                };
                var briefFileChanged = changes.Any(change => change.Path == "notes/BRIEF.md");

                TaskRoom ApplyingState(TaskRoom source)
                {
                    var updated = source;
                    if (briefFileChanged) ClearCheckpointCompression(updated);
                    if (todoFileChanged)
                    {
                        var preservedIDs = NullableTodosEqual(source.Todos, turn?.TodosAfter) ? turn?.TodosBefore : source.Todos;
                        updated.Todos = diskTodos is { } disk
                            ? TaskTodoItem.Merging(disk, preservedIDs ?? [], replacingPlan: true)
                            : null;
                    }
                    else if (includeChatTurn && turn is { } chatTurn && NullableTodosEqual(source.Todos, chatTurn.TodosAfter))
                    {
                        updated.Todos = chatTurn.TodosBefore;
                    }
                    if (includeChatTurn && turn is { } activeTurn)
                    {
                        var replyIndex = updated.Messages.FindIndex(candidate => candidate.Id == activeTurn.ReplyID);
                        if (replyIndex >= 0)
                        {
                            // Providers can mutate saved sessions in place; old IDs cannot restore their content.
                            for (var index = replyIndex; index < updated.Messages.Count; index++)
                            {
                                if (updated.Messages[index].AgentId is { } agentId) updated.AgentSessions.Remove(agentId);
                            }
                            var removeUser = activeTurn.UserMessageID is { } userID
                                && updated.Messages.Any(candidate => candidate.Id != activeTurn.ReplyID && candidate.SourceUserMessageID == userID)
                                ? null
                                : activeTurn.UserMessageID;
                            var userIndex = removeUser is { } removeID
                                ? updated.Messages.FindIndex(candidate => candidate.Id == removeID)
                                : -1;
                            if (Math.Min(replyIndex, userIndex < 0 ? replyIndex : userIndex) < (updated.CompressedUpToCount ?? 0))
                            {
                                ClearCheckpointCompression(updated);
                            }
                            updated.Messages.RemoveAll(candidate => candidate.Id == activeTurn.ReplyID || candidate.Id == removeUser);
                        }
                    }
                    else if (turn is { } retainedTurn)
                    {
                        var replyIndex = updated.Messages.FindIndex(candidate => candidate.Id == retainedTurn.ReplyID);
                        if (replyIndex >= 0)
                        {
                            // Retain the conversation, but its reverted files are no longer evidence for the next review.
                            updated.Messages[replyIndex] = updated.Messages[replyIndex] with { WorkspaceChanges = [] };
                        }
                    }
                    if (undo.Preview.RoundID is { } roundID)
                    {
                        updated.CheckpointTurns?.Remove(roundID);
                    }
                    updated.Messages.Add(message);
                    updated.UpdatedAt = message.Timestamp;
                    updated.LastAppliedUndo = undo.Preview.After;
                    return updated;
                }

                IsSavingCheckpoint = true;
                _persistDebounceCancellation?.Cancel();
                try
                {
                    // Publish the SQLite receipt before changing live state. Regular saves are paused
                    // until the receipt result is known, so a failed receipt cannot leak into a later save.
                    var persisted = MakePersistedSnapshot();
                    var persistedIdx = persisted.Rooms.FindIndex(candidate => candidate.Id == roomId);
                    if (persistedIdx < 0) throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.PendingRecovery);
                    persisted.Rooms[persistedIdx] = ApplyingState(original);
                    try
                    {
                        await Workspace.SaveUndoState(persisted);
                    }
                    catch (Exception)
                    {
                        try { await Workspace.CompensateCheckpointUndo(undo, current); }
                        catch { throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.PendingRecovery); }
                        throw; // preserve the original stack — bare rethrow of the catch exception
                    }
                    ValueList<TaskTodoItem>? previousTodos = null;
                    var currentIdx = LockedRoomIndex(roomId);
                    if (currentIdx is { } liveIdx)
                    {
                        previousTodos = Rooms[liveIdx].Todos;
                        MutateRoom(roomId, stored =>
                        {
                            // ApplyingState mutates the stored room in place (TaskRoom is a reference type).
                            ApplyingState(stored);
                        });
                        ClearWorkspaceDedupCache(roomId);
                        if (!todoFileChanged && !NullableTodosEqual(previousTodos, LockedRoom(roomId)?.Todos))
                        {
                            QueueTodoMirror(LockedRoom(roomId)?.Todos, LockedRoom(roomId)!);
                        }
                    }
                    await Workspace.FinalizeCheckpointUndo(undo, current);
                    var roomDir = Workspace.RoomDirectory(current);
                    var invalidatedPaths = changes
                        .Select(change => Paths.Append(roomDir, change.Path))
                        .ToHashSet(StringComparer.Ordinal);
                    RefreshGalaxyIndexInBackground(roomId: roomId, invalidating: invalidatedPaths);
                    ShowToast(notice);
                }
                finally
                {
                    IsSavingCheckpoint = false;
                    PersistImmediatelyAsync();
                }
            }
            catch (Exception error)
            {
                ShowToast(error.Message);
            }
            finally
            {
                _undoStates.Remove(roomId);
                RefreshCanUndoForCurrentRoom();
            }
        });
    }

    /// Swift `nonisolated private static func clearCheckpointCompression(in room: inout TaskRoom)`.
    private static void ClearCheckpointCompression(TaskRoom room)
    {
        room.CompressedUpToCount = null;
        room.VerifiedCompressionThrough = null;
        room.VerifiedCompressionBrief = null;
        room.AgentSessions.Clear();
    }

    private static string FormatUndoSummary(IReadOnlyList<WorkspaceHistory.Change> changes)
    {
        var visible = changes.Where(change =>
            !change.Path.Split('/').Any(segment => segment.StartsWith('.'))
            && change.Path is not ("AGENTS.md" or "CLAUDE.md" or "GEMINI.md")).ToList();
        var target = visible.Count == 0 ? [.. changes] : visible;
        var parts = target.Take(4).Select(change =>
        {
            var name = Paths.FileName(change.Path);
            return change.Kind switch
            {
                WorkspaceHistory.ChangeKind.Added => $"已删除 {name}",
                WorkspaceHistory.ChangeKind.Modified => $"已恢复 {name}",
                _ => $"已找回 {name}",
            };
        });
        var joined = string.Join("、", parts);
        if (target.Count > 4)
        {
            return $"{joined} 等 {target.Count} 个文件";
        }
        return joined.Length == 0 ? "工作区文件已还原" : joined;
    }
}
