namespace CrackCrew.Core;

/// <summary>OrchestratorStore+Execution.swift — sending messages, explicit review detection and the
/// @Mention / auto-relay routing, plus the core agent turn.</summary>
public sealed partial class OrchestratorStore
{
    public void SendUserMessage(string rawText)
    {
        SendUserMessage(rawText, null);
    }

    public void SendUserMessage(string rawText, (Guid ItemID, AgentConfig Agent)? todoAssignment)
    {
        if (!CanModifyData) return;
        var trimmed = rawText.Trim();
        if (trimmed.Length == 0) return;
        var idx = CurrentRoomIndex;
        if (idx is not { } roomIndex) return;

        // Auto-title fresh rooms from first user message
        var room = LockedRoom(Rooms[roomIndex].Id);
        if (room is null) return;
        if (room.Title == "新任务" || room.Title == "欢迎工作台")
        {
            var cleanTitle = System.Text.RegularExpressions.Regex.Replace(trimmed, @"@\S+", "").Trim();
            if (cleanTitle.Length > 0)
            {
                MutateRoom(room.Id, stored => stored.Title = Text.Prefix(cleanTitle, 16));
            }
        }

        var userMsg = new ChatMessage
        {
            SenderType = MessageSenderType.User,
            AgentId = null,
            SenderName = "我",
            Content = trimmed
        };
        MutateRoom(room.Id, stored =>
        {
            stored.Messages.Add(userMsg);
            stored.UpdatedAt = Dates.Now;
        });
        PersistImmediatelyAsync();

        var roomId = room.Id;

        // 1. Implicit Watchdog setup from natural chat (e.g. "@neon 做项目；@gpt 每隔1小时检查死循环")
        if (todoAssignment == null && WatchdogService.DetectWatchdogProposal(trimmed, roomId, Agents) is { } proposal)
        {
            _watchdogProposals[roomId] = proposal;
            RaiseChanged(nameof(WatchdogProposals));
            var target = Agents.FirstOrDefault(agent => agent.Id == proposal.TargetAgentId);
            if (target is { } watchdogTarget)
            {
                EnqueueRoomJob(roomId, canStop: true, userMessageID: userMsg.Id, work: async chain =>
                {
                    await ExecuteTurn(roomId, watchdogTarget, trimmed,
                        isRelay: false, forceNewSession: false, reviewState: null, chain: chain);
                });
                return;
            }
        }

        // 2. Parse explicit @mentions
        var mentionedAgents = todoAssignment is { } assignment
            ? [assignment.Item2]
            : ControlProtocolParser.MentionedAgents(trimmed, Agents, CurrentRoomMembers);

        // 3. Detect explicit review/audit prompt (e.g. "@gpt 审查 @neon" / "@gpt 帮我检查")
        //    Routes to the reviewing supervisor and activates the implicit Dynamic Island review pill!
        if (todoAssignment == null && WatchdogService.DetectExplicitReview(
                trimmed, mentionedAgents, Agents, Rooms[roomIndex].Messages) is { } explicitReview)
        {
            var reviewState = new ActiveReviewState
            {
                RoomId = roomId,
                Kind = ReviewKind.ExplicitReview,
                SupervisorAgentId = explicitReview.Supervisor.Id,
                SupervisorName = explicitReview.Supervisor.Name,
                TargetAgentId = explicitReview.Target?.Id,
                TargetName = explicitReview.Target?.Name ?? "当前任务",
                Accent = explicitReview.Supervisor.Accent,
                StageLabel = "正在审阅改动与输出"
            };
            EnqueueRoomJob(roomId, canStop: true, userMessageID: userMsg.Id, work: async chain =>
            {
                await ExecuteTurn(roomId, explicitReview.Supervisor, trimmed,
                    isRelay: false, forceNewSession: false, reviewState: reviewState, chain: chain);
            });
            return;
        }

        // 4. Standard routing: explicit @mentions or currently selected orchestrator
        List<AgentConfig> targets;
        if (mentionedAgents.Count == 0)
        {
            if (ActiveOrchestrator is { } orch)
            {
                targets = [orch];
            }
            else
            {
                ShowToast("请先启用至少一位 AI 成员");
                return;
            }
        }
        else
        {
            targets = mentionedAgents;
            // Ensure explicitly @mentioned agents are registered in this room's visible roster
            var roster = MembersIn(Rooms[roomIndex]).Select(member => member.Id).ToList();
            var rosterChanged = false;
            foreach (var candidate in targets)
            {
                if (roster.Contains(candidate.Id)) continue;
                roster.Add(candidate.Id);
                rosterChanged = true;
            }
            if (rosterChanged)
            {
                MutateRoom(roomId, stored => stored.MemberIds = new ValueList<string>(roster));
                PersistImmediatelyAsync();
            }
        }

        // 5. If user explicitly sent a numbered multi-step assignment with >=2 known @handles,
        //    populate the floating Todo board immediately (instead of waiting for a later orchestrator turn).
        if (todoAssignment == null)
        {
            var existingTodos = Rooms[roomIndex].Todos ?? [];
            var canReplaceExisting = existingTodos.Count == 0 || existingTodos.All(item => item.Status == TodoItemStatus.Done);
            if (canReplaceExisting)
            {
                var rosterHandles = new HashSet<string>(
                    MembersIn(Rooms[roomIndex]).Select(member => member.Handle.ToLowerInvariant()), StringComparer.Ordinal);
                var userPlan = ControlProtocolParser.ExtractNaturalNumberedPlan(trimmed, rosterHandles);
                if (userPlan.Count >= 2)
                {
                    MutateRoom(roomId, stored => stored.Todos = new ValueList<TaskTodoItem>(userPlan));
                    PersistImmediatelyAsync();
                    QueueTodoMirror(new ValueList<TaskTodoItem>(userPlan), LockedRoom(roomId)!);
                }
            }
        }

        EnqueueRoomJob(roomId, canStop: true, userMessageID: userMsg.Id, work: async chain =>
        {
            foreach (var target in targets)
            {
                if (chain.Cancelled) break;
                // Deduplicate: if an earlier agent already handed off to this target via [[NEXT]] relay,
                // never re-run the same target a second time for the same user message!
                if (chain.VisitedAgentIds.Contains(target.Id)) continue;
                await ExecuteTurn(roomId, target, trimmed,
                    isRelay: false, forceNewSession: false, reviewState: null, chain: chain,
                    todoItemID: todoAssignment?.ItemID);
            }
        });
    }

    public void StopCurrentRoomRuns()
    {
        var room = CurrentRoom;
        if (room is null) return;
        CancelAllRuns(room.Id);
        ShowToast("正在停止当前任务");
    }

    internal void CancelAllRuns(Guid roomId, bool includeFileJobs = false)
    {
        lock (_gate)
        {
            RoomJobs.RemoveAll(job => job.RoomId == roomId && (job.CanStop || includeFileJobs));
            if (RunningJobs.TryGetValue(roomId, out var job) && (job.CanStop || includeFileJobs))
            {
                job.Chain.Cancelled = true;
            }
            foreach (var handle in _activeHandles.Values.Where(handle => handle.RoomId == roomId))
            {
                handle.Cancel();
            }
        }
        if (WatchdogChecks.TryGetValue(roomId, out var check)) check.Cancel();
        UpdateOccupiedRooms();
    }

    // MARK: - Core Agent Execution + Explicit [[NEXT: @handle | ...]] Relay

    internal async Task ExecuteTurn(
        Guid roomId,
        AgentConfig requestedAgent,
        string instruction,
        bool isRelay,
        bool forceNewSession,
        ActiveReviewState? reviewState,
        RunChain chain,
        UsagePurpose usagePurpose = UsagePurpose.Conversation,
        Guid? todoItemID = null,
        Guid? reviewSourceReplyID = null)
    {
        if (!CanModifyData || chain.Cancelled || !await Workspace.FlushChatBeforeRunning()) return;
        if (!CanModifyData || chain.Cancelled) return;
        var rIdx = LockedRoomIndex(roomId);
        if (rIdx is not { } roomIndex) return;
        var agent = Locked(() => Agents.ToList()).FirstOrDefault(candidate => candidate.Id == requestedAgent.Id && candidate.IsEnabled);
        if (agent is null) return;
        var queuedRequestIndex = chain.LocateUserMessage(Rooms[roomIndex].Messages);
        if (!(chain.UserMessageID == null || queuedRequestIndex != null)) return;
        chain.VisitedAgentIds.Add(agent.Id);
        var configurationRevision = ConfigurationRevisions.GetValueOrDefault(agent.Id);
        var effectivePermission = PermissionMode;
        var isOrchestrator = agent.Id == chain.OrchestratorID;

        // 1. Instant UI feedback (<1ms on MainActor) before any background filesystem/git prep
        var msgId = Guid.NewGuid();
        var initialModelId = EffectiveModelDisplay(agent).RawId;
        var initialEffort = EffectiveReasoningEffortDisplay(agent).RawLevel;
        var placeholder = new ChatMessage
        {
            Id = msgId,
            SenderType = MessageSenderType.Agent,
            AgentId = agent.Id,
            SenderName = agent.Name,
            Content = "",
            Activities = [],
            IsStreaming = true,
            ResolvedModel = initialModelId.Length == 0 ? null : initialModelId,
            ResolvedReasoningEffort = initialEffort.Length == 0 ? null : initialEffort,
            SourceUserMessageID = chain.UserMessageID
        };
        var live = new LiveChatMessage(placeholder, roomId);
        lock (_gate) _liveMessagesByID[msgId] = live;
        MutateRoom(roomId, stored => stored.Messages.Add(placeholder));
        PersistImmediatelyAsync();
        SetRuntime(new AgentRuntimeState.Thinking(Dates.Now,
                reviewState?.StageLabel ?? (isRelay ? "已接单处理中..." : "准备中...")),
            agent.Id, roomId);
        if (reviewState is { } activeReview)
        {
            lock (_gate) _reviewsByRoom[roomId] = activeReview;
            RaiseChanged(nameof(ReviewsByRoom));
        }

        var handleKey = CrewRepository.UUIDText(roomId) + "-" + agent.Id;
        var handle = new ActiveRunHandle(agent.Id, roomId);
        lock (_gate) _activeHandles[handleKey] = handle;
        try
        {
            var roomSnapshot = LockedRoom(roomId)!;
            var existingSessionId = forceNewSession ? null : roomSnapshot.AgentSessions.GetValueOrDefault(agent.Id);
            var roomRoster = MembersIn(roomSnapshot);
            var roomDir = await Workspace.EnsureRoomReady(roomSnapshot, roomRoster);
            await Workspace.SyncRoomInfrastructureAsync(roomDir, roomRoster);
            var writeAccess = reviewState == null && effectivePermission != ExecutionPermissionMode.Safe && agent.Driver != DriverType.OpenAIAPI;
            WorkspaceHistory.Round? checkpoint = null;
            if (writeAccess && !handle.IsCancelled)
            {
                try
                {
                    checkpoint = await Workspace.BeginRound(roomSnapshot);
                }
                catch (Exception error)
                {
                    MutateMessage(roomId, msgId, message =>
                    {
                        var detail = $"无法建立本轮恢复点：{error.Message}";
                        message.Content = detail;
                        message.IsStreaming = false;
                        message.IsError = true;
                    });
                    SetRuntime(new AgentRuntimeState.Failure($"无法建立本轮恢复点：{error.Message}"), agent.Id, roomId);
                    PersistImmediatelyAsync();
                    return;
                }
            }
            var visibleFiles = await Workspace.ListVisibleFilesAsync(roomSnapshot);
            var workspaceBrief = await Workspace.ReadWorkspaceBriefAsync(roomSnapshot);
            var globalMemory = existingSessionId == null ? await Workspace.ReadGlobalMemoryAsync() : "";
            var recalledHistory = (isOrchestrator || existingSessionId == null) && !handle.IsCancelled
                ? await Galaxy.RecallContextBlockAsync(instruction, roomId)
                : null;

            var taskInstruction = todoItemID is { } itemID
                ? $"{instruction}\n只有实际完成该步骤后，才在回复末尾单独写 [[TODO-DONE: {CrewRepository.UUIDText(itemID)}]]（如需接力给下一位同事，另起一行写 [[NEXT: @handle | 任务与文件]]）。只汇报进度或需要补资料时不要写该标记。"
                : instruction;
            var contextKey = new ConversationKey(roomId, agent.Id);
            PromptContextBuilder.Delivery? previousContext = null;
            if (_deliveredContext.TryGetValue(contextKey, out var delivered)
                && delivered.SessionID == existingSessionId)
            {
                previousContext = delivered;
            }
            var promptContext = new PromptContextBuilder.Context(visibleFiles, workspaceBrief, roomSnapshot.Todos);
            ReviewEvidence? reviewEvidence = reviewState is { } state
                ? new ReviewEvidence(state, reviewSourceReplyID, roomSnapshot, instruction)
                : null;
            string? reviewPrompt = null;
            if (reviewState is { } reviewing && reviewEvidence is { } evidence)
            {
                var changes = await ReviewFileChanges(evidence.Subject, roomSnapshot);
                reviewPrompt = evidence.Prompt(reviewing.TargetName, changes);
            }
            var compiledPrompt = PromptContextBuilder.Build(
                agent, roomSnapshot, roomRoster, taskInstruction, promptContext, previousContext,
                globalMemory, recalledHistory, isOrchestrator,
                hasExistingSession: existingSessionId != null,
                queuedRequestIndex: queuedRequestIndex,
                includeRequestInHistory: isRelay,
                reviewPrompt: reviewPrompt);

            var events = new PendingChatEvents();
            if (!handle.IsCancelled)
            {
                SetRuntime(new AgentRuntimeState.Thinking(handle.StartedAt, "执行中..."), agent.Id, roomId);
            }
            var streamCancellation = new CancellationTokenSource();
            var streamUpdate = Task.Run(async () =>
            {
                try
                {
                    var saveAt = DateTimeOffset.UtcNow + TimeSpan.FromSeconds(2);
                    var dirty = false;
                    while (!streamCancellation.IsCancellationRequested)
                    {
                        await Task.Delay(33, streamCancellation.Token);
                        var batch = events.Drain();
                        dirty = dirty || batch.Text.Length > 0 || batch.Thinking.Length > 0 || batch.Activities.Count > 0;
                        var persistNow = dirty && DateTimeOffset.UtcNow >= saveAt;
                        // Swift's polling Task is created inside a @MainActor method, so folding the
                        // batch and the mid-turn persist run on the main actor there. Confining them
                        // here keeps `live` and the persisted snapshot single-threaded (the snapshot
                        // can splice live rooms against main-thread mutations) and keeps the persist
                        // submissions ordered against the turn-end save.
                        MainActor.Post(() =>
                        {
                            live.Append(batch);
                            if (persistNow)
                            {
                                dirty = false;
                                saveAt = DateTimeOffset.UtcNow + TimeSpan.FromSeconds(2);
                                PersistImmediatelyAsync();
                            }
                        });
                    }
                }
                catch (OperationCanceledException)
                {
                    // Swift `Task.cancel()` ends the polling loop between drains.
                }
            });
            var result = await Runner.Run(agent, compiledPrompt, roomDir, existingSessionId,
                readOnly: reviewState != null, permissionMode: effectivePermission, handle,
                onStreamDelta: events.AppendText,
                onActivity: events.AppendActivity,
                onThinkingDelta: events.AppendThinking,
                onUsageUpdate: events.UpdateUsage);
            RecordUsageEntry(roomId, roomSnapshot.Title, agent, result.ResolvedModel, result.Usage,
                result.DurationSeconds, usagePurpose);
            streamCancellation.Cancel();
            live.Append(events.Drain());

            var changedCards = new List<FileCardItem>();
            var fileChanges = new List<WorkspaceHistory.Change>();
            ValueList<ReviewFileChange>? recordedWorkspaceChanges = null;
            if (checkpoint is { } activeCheckpoint)
            {
                try
                {
                    var finished = await Workspace.FinishRound(activeCheckpoint, roomSnapshot);
                    changedCards = finished.Cards.ToList();
                    fileChanges = finished.Changes.ToList();
                    recordedWorkspaceChanges = new ValueList<ReviewFileChange>(fileChanges.Select(ToReviewFileChange));
                }
                catch (Exception error)
                {
                    result.ErrorKind = RunnerErrorKind.Generic;
                    result.ErrorMessage = $"本轮文件未完成核对，已保留恢复点：{error.Message}";
                }
            }
            lock (_gate)
            {
                if (ReferenceEquals(_activeHandles.GetValueOrDefault(handleKey), handle)) _activeHandles.Remove(handleKey);
            }

            var (textWithoutTodo, parsedTodos) = ControlProtocolParser.ParseTodoBlock(result.FinalText);
            var trailingControls = ControlProtocolParser.ParseTrailingControls(textWithoutTodo, todoItemID);
            var relayDirective = trailingControls.RelayDirective;
            var explicitlyCompleted = trailingControls.ExplicitlyCompleted;
            var cleanText = trailingControls.CleanedText;
            ValueList<TaskTodoItem>? diskTodos = null;
            var todoFileChanged = fileChanges.Any(change => change.Path == "notes/TODO.md");
            if (parsedTodos == null && result.ErrorKind == RunnerErrorKind.None && todoFileChanged)
            {
                diskTodos = await Workspace.ReadWorkspaceTodoAsync(roomSnapshot) is { } read
                    ? new ValueList<TaskTodoItem>(read)
                    : null;
            }

            var finalRoomIdx = LockedRoomIndex(roomId);
            var finalMsgIdx = finalRoomIdx is { } liveRoomIndex
                ? Rooms[liveRoomIndex].Messages.FindIndex(candidate => candidate.Id == msgId)
                : -1;
            if (finalRoomIdx is not { } roomIdxFinal || finalMsgIdx < 0) return;
            (RelayDirective Directive, AgentConfig Target)? acceptedRelay = null;
            string? relayRejection = null;
            if (relayDirective is { } directive && result.ErrorKind == RunnerErrorKind.None && !chain.Cancelled && !handle.IsCancelled)
            {
                if (chain.Hops >= chain.MaxHops)
                {
                    relayRejection = $"已达到自动接力上限（{chain.MaxHops} 跳），已暂停派发给 @{directive.TargetHandle}。";
                }
                else
                {
                    var target = ControlProtocolParser.FindAgentByHandle(directive.TargetHandle, MembersIn(Rooms[roomIdxFinal]));
                    if (target is { } relayTarget && relayTarget.Id != agent.Id)
                    {
                        if (AutomaticRelayBlockReason(relayTarget.Id, roomId, Dates.Now) is { } reason)
                        {
                            relayRejection = $"自动接力暂缓。@{relayTarget.Handle}{reason}，可以手动 @{relayTarget.Handle} 重试或换一位同事。";
                        }
                        else
                        {
                            acceptedRelay = (directive, relayTarget);
                        }
                    }
                    else
                    {
                        relayRejection = $"未派发给 @{directive.TargetHandle}。接力需要由当前房间的另一位启用成员接手。";
                    }
                }
            }
            MutateMessage(roomId, msgId, message => message.Activities = new ValueList<ToolActivity>(live.Message.Activities));

            var todosBefore = Rooms[roomIdxFinal].Todos;
            Guid? relayedTodoItemID = null;
            if (result.ErrorKind == RunnerErrorKind.None && !chain.Cancelled)
            {
                var existing = Rooms[roomIdxFinal].Todos ?? [];
                var plan = new ValueList<TaskTodoItem>(existing);
                var update = parsedTodos ?? diskTodos;
                if (update is { } incoming && (incoming.Count >= 2 || existing.Count > 0))
                {
                    plan = TaskTodoItem.Merging(incoming, existing, replacingPlan: diskTodos != null || incoming.Count >= 2);
                }
                else if (isOrchestrator && todoItemID == null)
                {
                    var knownHandles = new HashSet<string>(
                        roomRoster.Select(member => member.Handle.ToLowerInvariant()), StringComparer.Ordinal);
                    var inferred = ControlProtocolParser.ExtractNaturalNumberedPlan(cleanText, knownHandles);
                    // Passively inferred steps can start a plan. They cannot rewrite an existing plan.
                    if (inferred.Count >= 2 && existing.Count == 0)
                    {
                        plan = new ValueList<TaskTodoItem>(inferred);
                    }
                }
                if (explicitlyCompleted && todoItemID is { } completedID)
                {
                    var itemIndex = plan.FindIndex(item => item.Id == completedID);
                    if (itemIndex >= 0) plan[itemIndex] = plan[itemIndex] with { Status = TodoItemStatus.Done };
                }
                if (acceptedRelay is { } accepted && accepted.Target.Handle.ToLowerInvariant() is { } nextHandle)
                {
                    var nextSteps = Enumerable.Range(0, plan.Count).Where(index =>
                        plan[index].AssigneeHandle?.ToLowerInvariant() == nextHandle && plan[index].Status != TodoItemStatus.Done).ToList();
                    if (nextSteps.Count == 1)
                    {
                        plan[nextSteps[0]] = plan[nextSteps[0]] with { Status = TodoItemStatus.InProgress };
                        relayedTodoItemID = plan[nextSteps[0]].Id;
                    }
                }
                if (!plan.Equals(existing))
                {
                    MutateRoom(roomId, stored => stored.Todos = plan);
                    if (!todoFileChanged)
                    {
                        QueueTodoMirror(plan, LockedRoom(roomId)!);
                    }
                }
            }

            if (checkpoint is not null && fileChanges.Count > 0)
            {
                MutateRoom(roomId, stored =>
                {
                    stored.CheckpointTurns ??= [];
                    stored.CheckpointTurns[checkpoint.Id] = new CheckpointChatTurn
                    {
                        ReplyID = msgId,
                        UserMessageID = chain.UserMessageID,
                        TodosBefore = todosBefore,
                        TodosAfter = stored.Todos
                    };
                });
                if (CurrentRoom?.Id == roomId) RefreshCanUndoForCurrentRoom();
            }

            var finalThinking = result.ThinkingText.Trim();
            MutateMessage(roomId, msgId, message =>
            {
                message.IsStreaming = false;
                message.DurationSeconds = result.DurationSeconds;
                message.FileCards = new ValueList<FileCardItem>(changedCards);
                message.WorkspaceChanges = recordedWorkspaceChanges;
                if (finalThinking.Length > 0)
                {
                    message.ThinkingContent = Text.Count(finalThinking) > 8000 ? Text.Suffix(finalThinking, 8000) : finalThinking;
                }
                else if (live.Message.ThinkingContent?.Trim() is { } liveThink && liveThink.Length > 0)
                {
                    message.ThinkingContent = liveThink;
                }
                if (result.ResolvedModel is { } actualModel && actualModel.Length > 0)
                {
                    message.ResolvedModel = actualModel;
                }
                if (result.ResolvedReasoningEffort is { } actualEffort && actualEffort.Length > 0)
                {
                    message.ResolvedReasoningEffort = actualEffort;
                }
                if (result.Usage is { } usage && usage.HasData)
                {
                    message.Usage = usage;
                }
            });

            if (result.ErrorKind != RunnerErrorKind.None)
            {
                var finishedAt = Dates.Now;
                var wasCancelled = chain.Cancelled || handle.IsCancelled || result.ErrorKind == RunnerErrorKind.Cancelled;
                DateTimeOffset? retryAt = !wasCancelled && result.ErrorKind == RunnerErrorKind.RateLimited
                    ? finishedAt.Adding(600)
                    : null;
                if (!wasCancelled)
                {
                    RecordAutomaticRelayOutcome(result.ErrorKind, contextKey, finishedAt, retryAt);
                }
                MutateMessage(roomId, msgId, message =>
                {
                    message.IsError = result.ErrorKind != RunnerErrorKind.Cancelled;
                    var errNote = result.ErrorMessage ?? "执行中断";
                    message.Content = cleanText.Length == 0 ? errNote : cleanText + "\n\n> " + errNote;
                });
                if (retryAt is { } retry)
                {
                    SetRuntime(new AgentRuntimeState.RateLimited(retry, result.ErrorMessage ?? "执行中断"), agent.Id, roomId);
                }
                else if (result.ErrorKind == RunnerErrorKind.Cancelled)
                {
                    SetRuntime(AgentRuntimeState.Idle, agent.Id, roomId);
                }
                else
                {
                    SetRuntime(new AgentRuntimeState.Failure(result.ErrorMessage ?? "执行中断"), agent.Id, roomId);
                }
                PersistImmediatelyAsync();
                if (checkpoint != null) RefreshGalaxyIndexInBackground(roomId: roomId);
                return;
            }

            var silentEmptyTurn = cleanText.Length == 0 && fileChanges.Count == 0 && relayDirective == null
                && !explicitlyCompleted && parsedTodos == null;
            if (silentEmptyTurn)
            {
                if (!chain.Cancelled && !handle.IsCancelled)
                {
                    RecordAutomaticRelayOutcome(RunnerErrorKind.Generic, contextKey, Dates.Now);
                }
                var note = "本轮未收到有效回复且工作区无文件变动（可能被工具权限拦截、上下文超限或上游静默中断），建议重试或切换同事。";
                MutateMessage(roomId, msgId, message =>
                {
                    message.IsError = true;
                    message.Content = note;
                });
                MutateRoom(roomId, stored => stored.UpdatedAt = Dates.Now);
                SetRuntime(new AgentRuntimeState.Failure(note), agent.Id, roomId);
                PersistImmediatelyAsync();
                return;
            }

            if (!chain.Cancelled && !handle.IsCancelled)
            {
                RecordAutomaticRelayOutcome(RunnerErrorKind.None, contextKey, Dates.Now);
            }
            if (configurationRevision == ConfigurationRevisions.GetValueOrDefault(agent.Id) && !chain.Cancelled
                && result.SessionId is { } newSid && newSid.Length > 0 && !handle.IsCancelled)
            {
                MutateRoom(roomId, stored => stored.AgentSessions[agent.Id] = newSid);
                lock (_gate) _deliveredContext[contextKey] =
                    new PromptContextBuilder.Delivery(newSid, msgId, promptContext);
            }
            var storedText = cleanText.Length == 0 ? (relayRejection ?? "（已完成操作，未输出额外文本）") : cleanText;
            MutateMessage(roomId, msgId, message =>
            {
                message.Content = storedText;
                if (!chain.Cancelled && !handle.IsCancelled && reviewEvidence is { } completeEvidence)
                {
                    message.ReviewReceipt = completeEvidence.Receipt;
                }
                message.RelayTarget = acceptedRelay?.Target.Handle;
            });
            if (relayRejection is { } rejection && cleanText.Length > 0)
            {
                MutateRoom(roomId, stored => stored.Messages.Add(new ChatMessage
                {
                    SenderType = MessageSenderType.System,
                    AgentId = null,
                    SenderName = "接力保护",
                    Content = rejection
                }));
            }
            MutateRoom(roomId, stored => stored.UpdatedAt = Dates.Now);
            SetRuntime(AgentRuntimeState.Idle, agent.Id, roomId);
            PersistImmediatelyAsync();
            RefreshGalaxyIndexInBackground(roomId: roomId);
            MaybeAutoSummarizeRoomTitle(roomId, agent);

            if (acceptedRelay is { } relay && !chain.Cancelled && !handle.IsCancelled)
            {
                chain.Hops += 1;

                // Keep the review banner and the user's selected write policy for mixed editing requests.
                var relayLower = relay.Directive.Instruction.ToLowerInvariant();
                string[] reviewVerbs = ["审查", "审阅", "复核", "审计", "检查", "验收", "review", "audit"];
                string[] writeVerbs = ["修订", "修改", "更新", "写入", "合并", "补全", "落盘", "改写", "直接改", "fix", "edit", "update", "write"];
                var hasReviewVerb = reviewVerbs.Any(relayLower.Contains);
                var hasWriteVerb = writeVerbs.Any(relayLower.Contains);
                var isRelayReview = hasReviewVerb && !hasWriteVerb;
                ActiveReviewState? relayReviewState = isRelayReview
                    ? new ActiveReviewState
                    {
                        RoomId = roomId,
                        Kind = ReviewKind.ExplicitReview,
                        SupervisorAgentId = relay.Target.Id,
                        SupervisorName = relay.Target.Name,
                        TargetAgentId = agent.Id,
                        TargetName = agent.Name,
                        Accent = relay.Target.Accent,
                        StageLabel = $"正在审阅 {agent.Name} 的产出"
                    }
                    : null;

                await ExecuteTurn(
                    roomId,
                    relay.Target,
                    $"（由 {agent.Name} 派单）{relay.Directive.Instruction}",
                    isRelay: true,
                    forceNewSession: false,
                    reviewState: relayReviewState,
                    chain: chain,
                    todoItemID: relayedTodoItemID,
                    reviewSourceReplyID: relayReviewState == null ? null : msgId);
            }
        }
        finally
        {
            lock (_gate)
            {
                _liveMessagesByID.Remove(msgId);
                if (ReferenceEquals(_activeHandles.GetValueOrDefault(handleKey), handle)) _activeHandles.Remove(handleKey);
                if (reviewState is { } finishedReview
                    && _reviewsByRoom.TryGetValue(roomId, out var current) && current.Id == finishedReview.Id)
                {
                    _reviewsByRoom.Remove(roomId);
                }
            }
            RaiseChanged(nameof(ReviewsByRoom));
        }
    }

    /// Swift `ReviewFileChange.init(_ change: WorkspaceHistory.Change)`.
    internal static ReviewFileChange ToReviewFileChange(WorkspaceHistory.Change change)
        => new ReviewFileChange
        {
            Path = change.Path,
            Kind = change.Kind switch
            {
                WorkspaceHistory.ChangeKind.Added => ReviewFileChangeKind.Added,
                WorkspaceHistory.ChangeKind.Modified => ReviewFileChangeKind.Modified,
                _ => ReviewFileChangeKind.Deleted,
            }
        };

    // MARK: - Automatic Background Room Title Summarization (Aligned with ChatGPT / agy)

    private static readonly string[] PlaceholderTitleKeywords =
    [
        "待明确", "未明确", "待确认", "具体任务", "打招呼", "问候", "寒暄", "新任务", "欢迎工作台", "暂无"
    ];

    private static readonly HashSet<string> PureGreetingWords = new(StringComparer.Ordinal)
    {
        "你好", "您好", "哈喽", "嗨", "在吗", "在不在", "测试", "test", "hi", "hello", "hey", "ok", "好的", "嗯", "收到"
    };

    private bool IsPlaceholderTitle(string title)
    {
        var t = title.Trim();
        if (t.Length == 0 || Text.Count(t) <= 2) return true;
        if (PureGreetingWords.Contains(t.ToLowerInvariant())) return true;
        return PlaceholderTitleKeywords.Any(keyword => t.Contains(keyword, StringComparison.Ordinal));
    }

    private List<string> SubstantiveUserMessages(IReadOnlyList<ChatMessage> messages)
    {
        var results = new List<string>();
        foreach (var message in messages)
        {
            if (message.SenderType != MessageSenderType.User) continue;
            var stripped = System.Text.RegularExpressions.Regex
                .Replace(message.Content, @"@([A-Za-z0-9_\-\u4e00-\u9fa5]+)", "");
            // `trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))`.
            var start = 0;
            var end = stripped.Length;
            while (start < end && (char.IsWhiteSpace(stripped[start]) || char.IsPunctuation(stripped[start]))) start++;
            while (end > start && (char.IsWhiteSpace(stripped[end - 1]) || char.IsPunctuation(stripped[end - 1]))) end--;
            stripped = stripped[start..end];
            if (Text.Count(stripped) < 6) continue;
            if (PureGreetingWords.Contains(stripped.ToLowerInvariant())) continue;
            results.Add(message.Content);
        }
        return results;
    }

    private void MaybeAutoSummarizeRoomTitle(Guid roomId, AgentConfig fallbackAgent)
    {
        if (!CanModifyData) return;
        lock (_gate)
        {
            if (AutomaticTitles.ContainsKey(roomId)) return;
        }
        var idx = LockedRoomIndex(roomId);
        if (idx is not { } roomIndex) return;

        // Allow re-summarizing if a previous greeting-only turn left a placeholder title like "待明确具体任务"
        var room = Rooms[roomIndex];
        var titleStillNeedsSummary = room.HasAutoTitled != true || IsPlaceholderTitle(room.Title);
        if (!titleStillNeedsSummary) return;

        var meaningfulUsers = SubstantiveUserMessages(room.Messages);
        var agentMsgs = room.Messages.Where(message => message.SenderType == MessageSenderType.Agent
            && !message.IsError && !message.IsStreaming && message.Content.Trim().Length > 0).ToList();
        // Don't lock title on pure greeting ("你好" / "@dsfree"); wait until a real task prompt exists!
        if (meaningfulUsers.Count == 0 || agentMsgs.Count == 0) return;

        // Mark optimistically while running; if output is still a placeholder we'll unlock it below
        MutateRoom(roomId, stored => stored.HasAutoTitled = true);
        var roomSnapshot = LockedRoom(roomId)!;

        var userSnippet = string.Join("\n", meaningfulUsers.TakeLast(3).Select(content => Text.Prefix(content, 220)));
        var replySnippet = Text.Prefix(agentMsgs.Count > 0 ? agentMsgs[^1].Content : "", 360);

        var titlePrompt = $"""
        请根据以下对话中的核心任务，总结一个简洁精准的中文任务标题。
        严格要求：
        1. 长度控制在 4 到 12 个汉字（英文专有名词可保留）；
        2. 直指核心任务主题（例如「商铺开业筹备清单」「保安劳动合同起草」），禁止输出“待明确具体任务”“打招呼”“新任务”等空泛词；
        3. 只输出标题纯文本，不要任何引号、书名号、句号、序号或解释。

        【用户核心需求】
        {userSnippet}

        【AI 回复】
        {replySnippet}
        """;

        var handle = new ActiveRunHandle("_auto_titler", roomId);
        AutomaticTitles[roomId] = handle;
        _ = Task.Run(async () =>
        {
            var roomDir = Workspace.RoomDirectory(roomSnapshot);

            // Prefer zero-cost local opencode free model when available so we never burn Neon/GPT quota
            AgentConfig summarizer;
            if (EnvironmentResolver.Shared.ResolveBinary(DriverType.OpencodeCLI, "") is not null)
            {
                summarizer = new AgentConfig
                {
                    Id = "_auto_titler",
                    Name = "AutoTitler",
                    Handle = "titler",
                    RoleSummary = "",
                    Driver = DriverType.OpencodeCLI,
                    BinaryPath = "",
                    ModelId = "opencode/deepseek-v4.1-flash-free",
                    ReasoningEffort = "low",
                    ApiBaseURL = "",
                    ApiKey = "",
                    CustomCommandTemplate = "",
                    Accent = AgentAccent.Indigo,
                    CanBeOrchestrator = false,
                    IsEnabled = true
                };
            }
            else
            {
                var light = fallbackAgent with { ReasoningEffort = "low" };
                summarizer = light;
            }

            var res = await Runner.Run(summarizer, titlePrompt, roomDir, null,
                readOnly: true, permissionMode: ExecutionPermissionMode.Safe, handle: handle,
                onStreamDelta: static _ => { }, onActivity: static _ => { });

            await MainActor.Run(() =>
            {
                RecordUsageEntry(roomId, roomSnapshot.Title, summarizer, res.ResolvedModel, res.Usage,
                    res.DurationSeconds, UsagePurpose.Title);
                if (ReferenceEquals(AutomaticTitles.GetValueOrDefault(roomId), handle)) AutomaticTitles.Remove(roomId);
                return Task.CompletedTask;
            });
            if (res.ErrorKind != RunnerErrorKind.None || handle.IsCancelled)
            {
                await MainActor.Run(() =>
                {
                    if (LockedRoomIndex(roomId) is not null) MutateRoom(roomId, stored => stored.HasAutoTitled = false);
                return Task.CompletedTask;
                });
                return;
            }
            var cleaned = SanitizeGeneratedTitle(res.FinalText);
            if (Text.Count(cleaned) < 2)
            {
                await MainActor.Run(() =>
                {
                    if (LockedRoomIndex(roomId) is not null) MutateRoom(roomId, stored => stored.HasAutoTitled = false);
                return Task.CompletedTask;
                });
                return;
            }

            await MainActor.Run(() =>
            {
                if (LockedRoomIndex(roomId) is null) return Task.CompletedTask;
                if (IsPlaceholderTitle(cleaned))
                {
                    MutateRoom(roomId, stored => stored.HasAutoTitled = false);
                    return Task.CompletedTask;
                }
                MutateRoom(roomId, stored => stored.Title = cleaned);
                MutateRoom(roomId, stored => stored.HasAutoTitled = true);
                var updatedLedger = false;
                for (var uIdx = 0; uIdx < UsageEntries.Count; uIdx++)
                {
                    if (UsageEntries[uIdx].RoomId != roomId) continue;
                    UsageEntries[uIdx] = UsageEntries[uIdx] with { RoomTitle = cleaned };
                    updatedLedger = true;
                }
                if (updatedLedger)
                {
                    Workspace.SaveUsageLedgerAsync(UsageEntries);
                }
                PersistImmediatelyAsync();
                RefreshGalaxyIndexInBackground(roomId: roomId);
                return Task.CompletedTask;
            });
        });
    }

    private static string SanitizeGeneratedTitle(string raw)
    {
        string firstLine = "";
        foreach (var line in raw.Split('\n'))
        {
            var trimmedLine = line.Trim();
            if (trimmedLine.Length == 0) continue;
            firstLine = trimmedLine;
            break;
        }

        var cleaned = firstLine;
        string[] prefixes = ["标题：", "标题:", "任务标题：", "任务标题:", "# ", "## ", "- ", "• "];
        foreach (var prefix in prefixes)
        {
            if (cleaned.HasPrefix(prefix))
            {
                cleaned = cleaned[prefix.Length..].Trim(' ');
            }
        }

        cleaned = cleaned.Trim('"', '\'', '“', '”', '‘', '’', '《', '》', '「', '」', '【', '】', '*', '`', '。', '.', '!', '！', '?', '？', ':', '：', ';', '；', ' ');

        if (Text.Count(cleaned) > 18)
        {
            cleaned = Text.Prefix(cleaned, 18);
        }
        return cleaned;
    }

    private async Task<ValueList<ReviewFileChange>?> ReviewFileChanges(ChatMessage? subject, TaskRoom room)
    {
        if (subject is null) return null;
        if (subject.WorkspaceChanges is { } changes) return changes;
        // Older releases stored file cards, which exclude deletes. Only trust a Git preview tied to this reply.
        if (room.CheckpointTurns is { } turns && turns.Values.Any(turn => turn.ReplyID == subject.Id))
        {
            WorkspaceHistory.UndoPreview? preview = null;
            try { preview = await Workspace.PreviewLastRoundUndoAsync(room); } catch { }
            if (preview is { } found && CheckpointTurn(found, room)?.ReplyID == subject.Id)
            {
                return new ValueList<ReviewFileChange>(found.Changes.Select(ToReviewFileChange));
            }
        }
        if (subject.FileCards.Count == 0) return null;
        return new ValueList<ReviewFileChange>(subject.FileCards.Select(card =>
            new ReviewFileChange { Path = card.RelativePath, Kind = ReviewFileChangeKind.Recorded }));
    }

    public AgentConfig? FindAgentByHandle(string raw)
    {
        return ControlProtocolParser.FindAgentByHandle(raw, Locked(() => Agents.ToList()));
    }

    private void RecordAutomaticRelayOutcome(RunnerErrorKind result, ConversationKey key, DateTimeOffset now,
        DateTimeOffset? retryAt = null)
    {
        switch (result)
        {
            case RunnerErrorKind.None:
                lock (_gate) _automaticRelayFailures.Remove(key);
                break;
            case RunnerErrorKind.Cancelled:
                break;
            default:
                lock (_gate)
                {
                    if (!_automaticRelayFailures.TryGetValue(key, out var failures))
                    {
                        failures = new AutomaticRelayFailures();
                        _automaticRelayFailures[key] = failures;
                    }
                    failures.Record(now, retryAt);
                }
                break;
        }
    }

    private string? AutomaticRelayBlockReason(string agentId, Guid roomId, DateTimeOffset now)
    {
        lock (_gate)
        {
            if (_runtimeByRoom.TryGetValue(roomId, out var states)
                && states.TryGetValue(agentId, out var state)
                && state is AgentRuntimeState.RateLimited { RetryAt: { } retryAt } && retryAt > now)
            {
                return "暂处于限流冷却";
            }
            return _automaticRelayFailures.TryGetValue(new ConversationKey(roomId, agentId), out var failures)
                ? failures.Reason(now)
                : null;
        }
    }

    /// Read-modify-write of one stored message (Swift `rooms[idx].messages[i].field = value`).
    private void MutateMessage(Guid roomId, Guid messageId, Action<ChatMessage> mutate)
    {
        lock (_gate)
        {
            var roomIdx = _rooms.FindIndex(candidate => candidate.Id == roomId);
            if (roomIdx < 0) return;
            var messageIdx = _rooms[roomIdx].Messages.FindIndex(candidate => candidate.Id == messageId);
            if (messageIdx < 0) return;
            mutate(_rooms[roomIdx].Messages[messageIdx]);
        }
        RaiseChanged(nameof(Rooms));
    }
}

/// <summary>Swift `struct AutomaticRelayFailures` — the relay circuit breaker for one (room, agent).</summary>
public sealed class AutomaticRelayFailures
{
    private static readonly double Cooldown = 180;
    private DateTimeOffset? _mostRecentFailure;
    private int _consecutiveFailures;
    private DateTimeOffset? _rateLimitedUntil;

    public void Record(DateTimeOffset now, DateTimeOffset? retryAt)
    {
        if (_mostRecentFailure is { } previous && (now - previous).TotalSeconds < Cooldown)
        {
            _consecutiveFailures = 2;
        }
        else
        {
            _consecutiveFailures = 1;
        }
        _mostRecentFailure = now;
        if (retryAt is { } limit)
        {
            _rateLimitedUntil = _rateLimitedUntil is { } current && current > limit ? current : limit;
        }
    }

    public string? Reason(DateTimeOffset now)
    {
        if (_rateLimitedUntil is { } limited && limited > now) return "暂处于限流冷却";
        if (_consecutiveFailures >= 2 && _mostRecentFailure is { } previous && (now - previous).TotalSeconds < Cooldown)
        {
            return "近期连续运行失败";
        }
        return null;
    }
}
