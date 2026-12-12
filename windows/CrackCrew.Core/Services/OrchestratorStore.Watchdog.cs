namespace CrackCrew.Core;

/// <summary>OrchestratorStore+Watchdog.swift — the 100% implicit overnight supervisor loop.</summary>
public sealed partial class OrchestratorStore
{
    public void ConfirmWatchdogProposal(PendingWatchdogProposal proposal)
    {
        if (!CanModifyData) return;
        var roomId = proposal.RoomId;
        lock (_gate)
        {
            if (_watchdogProposals.GetValueOrDefault(roomId)?.Id != proposal.Id) return;
            _watchdogProposals.Remove(roomId);
        }
        RaiseChanged(nameof(WatchdogProposals));
        StartWatchdog(
            roomId,
            proposal.TargetAgentId,
            proposal.SupervisorAgentId,
            proposal.IntervalMinutes,
            proposal.MaxRestarts,
            proposal.Goal);
    }

    public void DismissWatchdogProposal()
    {
        if (SelectedRoomId is not { } roomId) return;
        lock (_gate) _watchdogProposals.Remove(roomId);
        RaiseChanged(nameof(WatchdogProposals));
    }

    public void StartWatchdog(
        Guid roomId,
        string targetAgentId,
        string supervisorAgentId,
        int intervalMinutes,
        int maxRestarts,
        string goal,
        bool localFirst = true)
    {
        if (!CanModifyData) return;
        var idx = LockedRoomIndex(roomId);
        if (idx is not { } roomIndex) return;
        if (WatchdogChecks.TryGetValue(roomId, out var running)) running.Cancel();
        var now = Dates.Now;
        var validInterval = WatchdogService.ValidInterval(intervalMinutes);
        var next = now.Adding(validInterval * 60);
        var agentsSnapshot = Locked(() => Agents.ToList());
        MutateRoom(roomId, stored => stored.Watchdog = new WatchdogConfig
        {
            IsEnabled = true,
            TargetAgentId = targetAgentId,
            SupervisorAgentId = supervisorAgentId,
            IntervalMinutes = validInterval,
            MaxRestarts = Math.Max(1, maxRestarts),
            RestartsUsed = 0,
            OriginalGoal = goal,
            LastCheckAt = null,
            NextCheckAt = next,
            LastVerdict = "等待首次巡检",
            LocalFirst = localFirst
        });

        var targetName = agentsSnapshot.FirstOrDefault(agent => agent.Id == targetAgentId)?.Name ?? targetAgentId;
        var supName = agentsSnapshot.FirstOrDefault(agent => agent.Id == supervisorAgentId)?.Name ?? supervisorAgentId;
        MutateRoom(roomId, stored => stored.Messages.Add(new ChatMessage
        {
            SenderType = MessageSenderType.Watchdog,
            AgentId = supervisorAgentId,
            SenderName = $"定时监工 · {supName}",
            Content = $"已开启定时监工：每 {validInterval} 分钟巡检一次 **{targetName}**（最多自动切断重启 {maxRestarts} 次）。已锁定防息屏休眠，夜间挂机请保持 Mac 插电不合盖。"
        }));
        PersistImmediatelyAsync();

        Watchdog.Schedule(roomId, validInterval, () =>
        {
            _ = MainActor.Run(async () => await PerformWatchdogInspection(roomId));
        });
    }

    public void StopWatchdog(Guid roomId)
    {
        Watchdog.Stop(roomId);
        if (WatchdogChecks.TryGetValue(roomId, out var running)) running.Cancel();
        if (LockedRoomIndex(roomId) is not null)
        {
            MutateRoom(roomId, stored =>
            {
                if (stored.Watchdog is { } watchdog)
                {
                    stored.Watchdog = watchdog with { IsEnabled = false, NextCheckAt = null };
                }
            });
            PersistImmediatelyAsync();
        }
    }

    public void RunWatchdogCheckNow(Guid roomId)
    {
        // A main-actor method in Swift, like the scheduled watchdog checks below.
        _ = MainActor.Run(async () => await PerformWatchdogInspection(roomId, forceModelReview: true));
    }

    internal void RestoreActiveWatchdogs()
    {
        foreach (var room in Locked(() => Rooms.ToList()))
        {
            if (room.Watchdog is { } watchdog && watchdog.IsEnabled)
            {
                Watchdog.Schedule(room.Id, watchdog.IntervalMinutes, () =>
                {
                    _ = MainActor.Run(async () => await PerformWatchdogInspection(room.Id));
                });
            }
        }
    }

    private async Task PerformWatchdogInspection(Guid roomId, bool forceModelReview = false)
    {
        if (!CanModifyData) return;
        var idx = LockedRoomIndex(roomId);
        var agentsSnapshot = Locked(() => Agents.ToList());
        var room = idx is { } roomIndex ? Rooms[roomIndex] : null;
        if (room?.Watchdog is not { } watchdog || !watchdog.IsEnabled) return;
        var target = agentsSnapshot.FirstOrDefault(agent => agent.Id == watchdog.TargetAgentId);
        var supervisor = agentsSnapshot.FirstOrDefault(agent => agent.Id == watchdog.SupervisorAgentId);
        if (target is null || supervisor is null) return;

        var checkHandle = new ActiveRunHandle(supervisor.Id, roomId);
        lock (_gate)
        {
            // Guard and register in one critical section: two timer ticks (or a manual run racing a
            // tick) must not both pass the check before either registers — the read above is
            // idempotent, so racing calls only ever differ in which one wins the registration.
            if (WatchdogChecks.ContainsKey(roomId)) return;
            WatchdogChecks[roomId] = checkHandle;
        }
        UpdateOccupiedRooms();
        TaskRoom roomSnapshot;
        try
        {
            var now = Dates.Now;
            MutateRoom(roomId, stored =>
            {
                if (stored.Watchdog is { } config)
                {
                    stored.Watchdog = config with
                    {
                        LastCheckAt = now,
                        NextCheckAt = now.Adding(WatchdogService.ValidInterval(config.IntervalMinutes) * 60)
                    };
                }
            });

            // If target is currently rate-limited, don't falsely treat it as stuck!
            lock (_gate)
            {
                if (_runtimeByRoom.TryGetValue(roomId, out var states)
                    && states.TryGetValue(target.Id, out var state)
                    && state is AgentRuntimeState.RateLimited limited
                    && (limited.RetryAt is not { } retry || retry > now))
                {
                    MutateRoom(roomId, stored => stored.Messages.Add(new ChatMessage
                    {
                        SenderType = MessageSenderType.Watchdog,
                        AgentId = supervisor.Id,
                        SenderName = $"定时监工 · {supervisor.Name}",
                        Content = $"本次巡检发现 {target.Name} 处于限流/配额等待状态（非死循环），已跳过强制切断：{limited.Detail}"
                    }));
                    PersistImmediatelyAsync();
                    return;
                }
            }

            var handleKey = CrewRepository.UUIDText(roomId) + "-" + target.Id;
            ActiveRunHandle? liveHandle;
            lock (_gate) _activeHandles.TryGetValue(handleKey, out liveHandle);
            if (watchdog.LocalFirst == true && !forceModelReview)
            {
                string? summary;
                if (liveHandle is { } running)
                {
                    var telemetry = running.TelemetrySnapshot();
                    summary = telemetry.IdleSeconds < 90 && !running.IsCancelled ? "目标近期有输出或活动。" : null;
                }
                else
                {
                    summary = "当前无活跃运行。";
                }
                if (summary is { } localSummary)
                {
                    MutateRoom(roomId, stored =>
                    {
                        if (stored.Watchdog is { } config)
                        {
                            stored.Watchdog = config with { LastVerdict = localSummary };
                        }
                        stored.Messages.Add(new ChatMessage
                        {
                            SenderType = MessageSenderType.Watchdog,
                            AgentId = supervisor.Id,
                            SenderName = $"定时监工 · {supervisor.Name}",
                            Content = localSummary
                        });
                    });
                    PersistImmediatelyAsync();
                    return;
                }
            }

            // Activate implicit Dynamic Island review pill during Watchdog inspection
            var reviewState = new ActiveReviewState
            {
                RoomId = roomId,
                Kind = ReviewKind.WatchdogCheckup,
                SupervisorAgentId = supervisor.Id,
                SupervisorName = supervisor.Name,
                TargetAgentId = target.Id,
                TargetName = target.Name,
                Accent = supervisor.Accent,
                StageLabel = "正在巡检运行状态与文件改动"
            };
            lock (_gate) _reviewsByRoom[roomId] = reviewState;
            RaiseChanged(nameof(ReviewsByRoom));
            try
            {
                roomSnapshot = LockedRoom(roomId)!;
                var roomDir = await Workspace.EnsureRoomReady(roomSnapshot, agentsSnapshot);
                var visibleFiles = await Workspace.ListVisibleFilesAsync(roomSnapshot);
                var recentTargetMsgs = string.Join("\n---\n", roomSnapshot.Messages
                    .Where(message => message.AgentId == target.Id)
                    .TakeLast(2)
                    .Select(message => message.Content));

                string telemetryText;
                ulong? inspectedProgressVersion = liveHandle?.ProgressVersion;
                if (liveHandle is { } active)
                {
                    var snap = active.TelemetrySnapshot();
                    telemetryText = $"""
                    目标状态：正在运行中
                    已持续运行：{snap.ElapsedSeconds} 秒
                    距上次有输出：{snap.IdleSeconds} 秒
                    最近活动记录：
                    {string.Join("\n", snap.Activities.TakeLast(12))}
                    最近输出尾部：
                    {Text.Suffix(snap.OutputTail, 1200)}
                    错误输出尾部：
                    {Text.Suffix(snap.StderrTail, 500)}
                    """;
                }
                else
                {
                    telemetryText = $"""
                    目标状态：当前无活跃运行进程（已结束或空闲）
                    最近一次回复摘录：
                    {Text.Suffix(recentTargetMsgs, 1200)}
                    """;
                }

                var checkupPrompt = $"""
                你是 GlassCrew 的定时监工（{supervisor.Name}），现在对同事「{target.Name}」做例行健康巡检。
                原始任务目标：{watchdog.OriginalGoal}
                当前共享目录文件：{(visibleFiles.Count == 0 ? "（暂无）" : string.Join(", ", visibleFiles.Take(25)))}

                实时体检数据：
                {telemetryText}

                严格按以下格式回复：
                - 进展正常或已完成：
                  STATUS: HEALTHY
                  SUMMARY: 一句话中文汇报当前进展
                - 明显陷入死循环、长时间无输出卡死或反复同一报错：
                  STATUS: STUCK
                  SUMMARY: 一句话说明卡在哪里
                  CORRECTION: 给 {target.Name} 全新重跑的可执行纠偏指令
                """;

                var res = await Runner.Run(supervisor, checkupPrompt, roomDir, null,
                    readOnly: true, handle: checkHandle, onStreamDelta: static _ => { }, onActivity: static _ => { });

                RecordUsageEntry(roomId, roomSnapshot.Title, supervisor, res.ResolvedModel, res.Usage,
                    res.DurationSeconds, UsagePurpose.Watchdog);
                var rIdx = LockedRoomIndex(roomId);
                if (checkHandle.IsCancelled || rIdx is null) return;
                var latest = Rooms[rIdx.Value];
                if (latest.Watchdog?.IsEnabled != true
                    || latest.Watchdog?.TargetAgentId != target.Id
                    || latest.Watchdog?.SupervisorAgentId != supervisor.Id) return;

                if (res.ErrorKind != RunnerErrorKind.None)
                {
                    MutateRoom(roomId, stored => stored.Messages.Add(new ChatMessage
                    {
                        SenderType = MessageSenderType.Watchdog,
                        AgentId = supervisor.Id,
                        SenderName = $"定时监工 · {supervisor.Name}",
                        Content = $"本次巡检调用 {supervisor.Name} 失败（{res.ErrorMessage ?? "未知错误"}），等待下一周期重试。"
                    }));
                    PersistImmediatelyAsync();
                    return;
                }

                if (WatchdogService.ParseVerdict(res.FinalText) is not { } verdict)
                {
                    MutateRoom(roomId, stored =>
                    {
                        if (stored.Watchdog is { } config)
                        {
                            stored.Watchdog = config with { LastVerdict = "巡检结论格式无法确认" };
                        }
                    });
                    PersistImmediatelyAsync();
                    return;
                }
                MutateRoom(roomId, stored =>
                {
                    if (stored.Watchdog is { } config)
                    {
                        stored.Watchdog = config with { LastVerdict = verdict.Summary };
                    }
                });

                if (!verdict.IsStuck)
                {
                    MutateRoom(roomId, stored => stored.Messages.Add(new ChatMessage
                    {
                        SenderType = MessageSenderType.Watchdog,
                        AgentId = supervisor.Id,
                        SenderName = $"定时监工 · {supervisor.Name}",
                        Content = $"✅ 巡检正常：{verdict.Summary}"
                    }));
                    PersistImmediatelyAsync();
                    return;
                }

                lock (_gate)
                {
                    if (liveHandle is null
                        || inspectedProgressVersion is null
                        || !ReferenceEquals(_activeHandles.GetValueOrDefault(handleKey), liveHandle)
                        || !liveHandle.CancelIfNoProgress(inspectedProgressVersion.Value, byWatchdog: true))
                    {
                        MutateRoom(roomId, stored => stored.Messages.Add(new ChatMessage
                        {
                            SenderType = MessageSenderType.Watchdog,
                            AgentId = supervisor.Id,
                            SenderName = $"定时监工 · {supervisor.Name}",
                            Content = "巡检结果已过期，运行已更换或出现新进展。"
                        }));
                        PersistImmediatelyAsync();
                        return;
                    }
                }
                var used = Rooms[LockedRoomIndex(roomId)!.Value].Watchdog?.RestartsUsed ?? 0;
                var maxR = Rooms[LockedRoomIndex(roomId)!.Value].Watchdog?.MaxRestarts ?? 3;

                if (used >= maxR)
                {
                    StopWatchdog(roomId);
                    MutateRoom(roomId, stored => stored.Messages.Add(new ChatMessage
                    {
                        SenderType = MessageSenderType.Watchdog,
                        AgentId = supervisor.Id,
                        SenderName = $"定时监工 · {supervisor.Name}",
                        Content = $"🛑 发现 {target.Name} 再次异常（{verdict.Summary}），已达到自动重启上限（{maxR} 次）。已切断进程并停止挂机，等你查看。"
                    }));
                    PersistImmediatelyAsync();
                    return;
                }

                MutateRoom(roomId, stored =>
                {
                    if (stored.Watchdog is { } config)
                    {
                        stored.Watchdog = config with { RestartsUsed = used + 1 };
                    }
                    // Clear target's old poisoned session so restart starts fresh!
                    stored.AgentSessions.Remove(target.Id);
                    stored.Messages.Add(new ChatMessage
                    {
                        SenderType = MessageSenderType.Watchdog,
                        AgentId = supervisor.Id,
                        SenderName = $"定时监工 · {supervisor.Name}",
                        Content = $"⚠️ 检测到 {target.Name} 疑似死循环/卡滞：{verdict.Summary}\n正在停止旧进程，文件核对完成后以新会话重跑（第 {used + 1}/{maxR} 次自动重启）。\n纠偏方向：{verdict.Correction}"
                    });
                });
                PersistImmediatelyAsync();

                var restartPrompt = $"""
                [定时监工切断重启 · 全新干净上下文]
                上一轮执行疑似陷入死循环或停滞，已由 {supervisor.Name} 切断。请先查看当前共享目录里已有的有效文件，不要重复弯路，按以下目标与纠偏建议推进：

                【原始目标】
                {watchdog.OriginalGoal}

                【监工 {supervisor.Name} 纠偏建议】
                {verdict.Correction}
                """;

                EnqueueRoomJob(roomId, canStop: true, userMessageID: null, work: async chain =>
                {
                    if (LockedRoom(roomId)?.Watchdog?.IsEnabled != true) return;
                    await ExecuteTurn(roomId, target, restartPrompt,
                        isRelay: true, forceNewSession: true, reviewState: null, chain: chain,
                        usagePurpose: UsagePurpose.WatchdogRestart);
                });
            }
            finally
            {
                lock (_gate)
                {
                    if (_reviewsByRoom.TryGetValue(roomId, out var current) && current.Id == reviewState.Id)
                    {
                        _reviewsByRoom.Remove(roomId);
                    }
                }
                RaiseChanged(nameof(ReviewsByRoom));
            }
        }
        finally
        {
            if (ReferenceEquals(WatchdogChecks.GetValueOrDefault(roomId), checkHandle))
            {
                WatchdogChecks.Remove(roomId);
                UpdateOccupiedRooms();
            }
        }
    }
}
