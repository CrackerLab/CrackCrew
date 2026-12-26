import Foundation

extension OrchestratorStore {
    // MARK: - Watchdog Management (100% Implicit Overnight Supervisor Loop)

    public func confirmWatchdogProposal(_ proposal: PendingWatchdogProposal) {
        guard canModifyData else { return }
        let roomId = proposal.roomId
        guard watchdogProposals[roomId]?.id == proposal.id else { return }
        watchdogProposals.removeValue(forKey: roomId)
        startWatchdog(
            roomId: roomId,
            targetAgentId: proposal.targetAgentId,
            supervisorAgentId: proposal.supervisorAgentId,
            intervalMinutes: proposal.intervalMinutes,
            maxRestarts: proposal.maxRestarts,
            goal: proposal.goal
        )
    }

    public func dismissWatchdogProposal() {
        guard let roomId = selectedRoomId else { return }
        watchdogProposals.removeValue(forKey: roomId)
    }

    public func startWatchdog(
        roomId: UUID,
        targetAgentId: String,
        supervisorAgentId: String,
        intervalMinutes: Int,
        maxRestarts: Int,
        goal: String,
        localFirst: Bool = true
    ) {
        guard canModifyData else { return }
        guard let idx = rooms.firstIndex(where: { $0.id == roomId }) else { return }
        guard let target = enabledWatchdogAgent(targetAgentId, in: rooms[idx]),
              let supervisor = enabledWatchdogAgent(supervisorAgentId, in: rooms[idx]) else {
            showToast("请先把监工和执行成员加入本群并启用。")
            return
        }
        watchdogChecks[roomId]?.cancel()
        let now = Date()
        let intervalMinutes = WatchdogService.validInterval(intervalMinutes)
        let next = now.addingTimeInterval(TimeInterval(intervalMinutes * 60))
        rooms[idx].watchdog = WatchdogConfig(
            isEnabled: true,
            targetAgentId: targetAgentId,
            supervisorAgentId: supervisorAgentId,
            intervalMinutes: intervalMinutes,
            maxRestarts: max(1, maxRestarts),
            restartsUsed: 0,
            originalGoal: goal,
            lastCheckAt: nil,
            nextCheckAt: next,
            lastVerdict: "等待首次巡检",
            localFirst: localFirst
        )

        rooms[idx].messages.append(ChatMessage(
            senderType: .watchdog,
            agentId: supervisorAgentId,
            senderName: "定时监工 · \(supervisor.name)",
            content: "已开启定时监工：每 \(intervalMinutes) 分钟巡检一次 **\(target.name)**（最多自动切断重启 \(maxRestarts) 次）。已锁定防息屏休眠，夜间挂机请保持 Mac 插电不合盖。"
        ))
        persistImmediatelyAsync()

        watchdog.schedule(roomId: roomId, intervalMinutes: intervalMinutes) { [weak self] in
            Task { @MainActor in
                await self?.performWatchdogInspection(roomId: roomId)
            }
        }
    }

    public func stopWatchdog(roomId: UUID) {
        stopWatchdog(roomId: roomId, reason: nil)
    }

    func stopWatchdog(roomId: UUID, reason: String?) {
        watchdog.stop(roomId: roomId)
        watchdogChecks[roomId]?.cancel()
        if let idx = rooms.firstIndex(where: { $0.id == roomId }) {
            rooms[idx].watchdog?.isEnabled = false
            rooms[idx].watchdog?.nextCheckAt = nil
            if let reason {
                rooms[idx].watchdog?.lastVerdict = reason
                rooms[idx].messages.append(ChatMessage(senderType: .system, senderName: "定时监工", content: reason))
            }
            persistImmediatelyAsync()
        }
    }

    func stopWatchdogsInvolving(agentId: String, reason: String) {
        let affectedRoomIDs = rooms.compactMap { room -> UUID? in
            guard let wd = room.watchdog, wd.isEnabled,
                  wd.targetAgentId == agentId || wd.supervisorAgentId == agentId else { return nil }
            return room.id
        }
        for roomId in affectedRoomIDs {
            stopWatchdog(roomId: roomId, reason: reason)
        }
    }

    private func enabledWatchdogAgent(_ id: String, in room: TaskRoom) -> AgentConfig? {
        members(in: room).first { $0.id == id }
    }

    public func runWatchdogCheckNow(roomId: UUID) {
        Task {
            await performWatchdogInspection(roomId: roomId, forceModelReview: true)
        }
    }

    func restoreActiveWatchdogs() {
        for room in rooms {
            if let wd = room.watchdog, wd.isEnabled {
                guard enabledWatchdogAgent(wd.targetAgentId, in: room) != nil,
                      enabledWatchdogAgent(wd.supervisorAgentId, in: room) != nil else {
                    stopWatchdog(roomId: room.id, reason: "巡检成员已离群或停用，已停止定时监工。")
                    continue
                }
                watchdog.schedule(roomId: room.id, intervalMinutes: wd.intervalMinutes) { [weak self] in
                    Task { @MainActor in
                        await self?.performWatchdogInspection(roomId: room.id)
                    }
                }
            }
        }
    }

    func performWatchdogInspection(roomId: UUID, forceModelReview: Bool = false) async {
        guard canModifyData else { return }
        guard let idx = rooms.firstIndex(where: { $0.id == roomId }),
              let wd = rooms[idx].watchdog, wd.isEnabled else { return }
        guard let target = enabledWatchdogAgent(wd.targetAgentId, in: rooms[idx]),
              let supervisor = enabledWatchdogAgent(wd.supervisorAgentId, in: rooms[idx]) else {
            stopWatchdog(roomId: roomId, reason: "巡检成员已离群或停用，已停止定时监工。")
            return
        }
        guard watchdogChecks[roomId] == nil, inputHoldReason(in: roomId) == nil else { return }
        // Waiting for a person is a valid end state, not a stalled model. Do not spend
        // quota on a scheduled inspection or restart the task behind a decision card.
        guard rooms[idx].openDecisionIDs.isEmpty else {
            if forceModelReview { showToast("正在等你决定，请先处理本群的问题。") }
            return
        }

        let checkHandle = ActiveRunHandle(agentId: supervisor.id, roomId: roomId)
        watchdogChecks[roomId] = checkHandle
        updateOccupiedRooms()
        defer {
            if watchdogChecks[roomId] === checkHandle {
                watchdogChecks.removeValue(forKey: roomId)
                updateOccupiedRooms()
            }
        }
        let now = Date()
        rooms[idx].watchdog?.lastCheckAt = now
        rooms[idx].watchdog?.nextCheckAt = now.addingTimeInterval(TimeInterval(WatchdogService.validInterval(wd.intervalMinutes) * 60))

        // If target is currently rate-limited, don't falsely treat it as stuck!
        if case .rateLimited(let retryAt, let detail) = runtimeByRoom[roomId]?[target.id],
           retryAt.map({ $0 > now }) ?? true {
            rooms[idx].watchdog?.lastVerdict = "\(target.name) 处于限流或配额等待状态"
            rooms[idx].messages.append(ChatMessage(
                senderType: .watchdog,
                agentId: supervisor.id,
                senderName: "定时监工 · \(supervisor.name)",
                content: "本次巡检发现 \(target.name) 处于限流/配额等待状态（非死循环），已跳过强制切断：\(detail)"
            ))
            persistImmediatelyAsync()
            return
        }

        let handleKey = "\(roomId.uuidString)-\(target.id)"
        let liveHandle = activeHandles[handleKey]
        if wd.localFirst == true, !forceModelReview {
            let summary: String?
            if let liveHandle {
                let telemetry = liveHandle.telemetrySnapshot()
                summary = telemetry.idleSeconds < 90 && !liveHandle.isCancelled ? "目标近期有输出或活动。" : nil
            } else {
                summary = "当前无活跃运行。"
            }
            if let summary {
                rooms[idx].watchdog?.lastVerdict = summary
                scheduleDebouncedPersist(delayMs: 300)
                return
            }
        }

        // Activate implicit Dynamic Island review pill during Watchdog inspection
        let reviewState = ActiveReviewState(
            roomId: roomId,
            kind: .watchdogCheckup,
            supervisorAgentId: supervisor.id,
            supervisorName: supervisor.name,
            targetAgentId: target.id,
            targetName: target.name,
            accent: supervisor.accent,
            stageLabel: "正在巡检运行状态与文件改动"
        )
        reviewsByRoom[roomId] = reviewState
        defer { if reviewsByRoom[roomId]?.id == reviewState.id { reviewsByRoom.removeValue(forKey: roomId) } }

        let roomSnapshot = rooms[idx]
        let roomDir = await workspace.ensureRoomReady(for: roomSnapshot, agents: members(in: roomSnapshot))
        let visibleFiles = await workspace.listVisibleFilesAsync(in: roomSnapshot)
        guard !checkHandle.isCancelled else { return }
        let recentTargetMsgs = roomSnapshot.messages.reversed().lazy
            .filter { $0.senderType == .agent && $0.agentId == target.id && $0.canIncludeInContext }
            .prefix(2).reversed().map(\.content).joined(separator: "\n---\n")

        var telemetryText = ""
        let inspectedProgressVersion = liveHandle?.progressVersion
        if let lh = liveHandle {
            let snap = lh.telemetrySnapshot()
            telemetryText = """
            目标状态：正在运行中
            已持续运行：\(snap.elapsedSeconds) 秒
            距上次有输出：\(snap.idleSeconds) 秒
            最近活动记录：
            \(snap.activities.suffix(12).joined(separator: "\n"))
            最近输出尾部：
            \(String(snap.outputTail.suffix(1200)))
            错误输出尾部：
            \(String(snap.stderrTail.suffix(500)))
            """
        } else {
            telemetryText = """
            目标状态：当前无活跃运行进程（已结束或空闲）
            最近一次回复摘录：
            \(String(recentTargetMsgs.suffix(1200)))
            """
        }

        let checkupPrompt = """
        你是 GlassCrew 的定时监工（\(supervisor.name)），现在对同事「\(target.name)」做例行健康巡检。
        原始任务目标：\(wd.originalGoal)
        当前共享目录文件：\(visibleFiles.isEmpty ? "（暂无）" : visibleFiles.prefix(25).joined(separator: ", "))

        实时体检数据：
        \(telemetryText)

        严格按以下格式回复：
        - 进展正常或已完成：
          STATUS: HEALTHY
          SUMMARY: 一句话中文汇报当前进展
        - 明显陷入死循环、长时间无输出卡死或反复同一报错：
          STATUS: STUCK
          SUMMARY: 一句话说明卡在哪里
          CORRECTION: 给 \(target.name) 全新重跑的可执行纠偏指令
        """

        let res = await runner.run(
            agent: supervisor,
            prompt: checkupPrompt,
            workingDirectory: roomDir,
            sessionId: nil, // One-shot clean checkup, keeps supervisor session clean
            readOnly: true,
            handle: checkHandle,
            onStreamDelta: { _ in },
            onActivity: { _ in }
        )

        recordUsageEntry(roomId: roomId, roomTitle: roomSnapshot.title, agent: supervisor,
                         resolvedModelId: res.resolvedModel, usage: res.usage,
                         durationSeconds: res.durationSeconds, purpose: .watchdog)
        guard !checkHandle.isCancelled, let rIdx = rooms.firstIndex(where: { $0.id == roomId }),
              rooms[rIdx].watchdog?.isEnabled == true, rooms[rIdx].openDecisionIDs.isEmpty,
              rooms[rIdx].watchdog?.targetAgentId == target.id,
              rooms[rIdx].watchdog?.supervisorAgentId == supervisor.id else { return }

        if res.errorKind != .none {
            rooms[rIdx].messages.append(ChatMessage(
                senderType: .watchdog,
                agentId: supervisor.id,
                senderName: "定时监工 · \(supervisor.name)",
                content: "本次巡检调用 \(supervisor.name) 失败（\(res.errorMessage ?? "未知错误")），等待下一周期重试。"
            ))
            persistImmediatelyAsync()
            return
        }

        guard let verdict = WatchdogService.parseVerdict(res.finalText) else {
            rooms[rIdx].watchdog?.lastVerdict = "巡检结论格式无法确认"
            persistImmediatelyAsync()
            return
        }
        rooms[rIdx].watchdog?.lastVerdict = verdict.summary

        if !verdict.isStuck {
            if forceModelReview {
                rooms[rIdx].messages.append(ChatMessage(
                    senderType: .watchdog,
                    agentId: supervisor.id,
                    senderName: "定时监工 · \(supervisor.name)",
                    content: "✅ 巡检正常：\(verdict.summary)"
                ))
                persistImmediatelyAsync()
            } else {
                scheduleDebouncedPersist(delayMs: 300)
            }
            return
        }

        guard let liveHandle, let inspectedProgressVersion, activeHandles[handleKey] === liveHandle,
              liveHandle.cancelIfNoProgress(since: inspectedProgressVersion, byWatchdog: true) else {
            rooms[rIdx].messages.append(ChatMessage(senderType: .watchdog, agentId: supervisor.id,
                                                    senderName: "定时监工 · \(supervisor.name)",
                                                    content: "巡检结果已过期，运行已更换或出现新进展。"))
            persistImmediatelyAsync()
            return
        }
        let used = rooms[rIdx].watchdog?.restartsUsed ?? 0
        let maxR = rooms[rIdx].watchdog?.maxRestarts ?? 3
        let latestIdx = rIdx

        if used >= maxR {
            stopWatchdog(roomId: roomId)
            rooms[latestIdx].messages.append(ChatMessage(
                senderType: .watchdog,
                agentId: supervisor.id,
                senderName: "定时监工 · \(supervisor.name)",
                content: "🛑 发现 \(target.name) 再次异常（\(verdict.summary)），已达到自动重启上限（\(maxR) 次）。已切断进程并停止挂机，等你查看。"
            ))
            persistImmediatelyAsync()
            return
        }

        rooms[latestIdx].watchdog?.restartsUsed = used + 1
        // Clear target's old poisoned session so restart starts fresh!
        clearRoomSession(for: target.id, at: latestIdx)

        rooms[latestIdx].messages.append(ChatMessage(
            senderType: .watchdog,
            agentId: supervisor.id,
            senderName: "定时监工 · \(supervisor.name)",
            content: "⚠️ 检测到 \(target.name) 疑似死循环/卡滞：\(verdict.summary)\n正在停止旧进程，文件核对完成后以新会话重跑（第 \(used + 1)/\(maxR) 次自动重启）。\n纠偏方向：\(verdict.correction)"
        ))
        persistImmediatelyAsync()

        let restartPrompt = """
        [定时监工切断重启 · 全新干净上下文]
        上一轮执行疑似陷入死循环或停滞，已由 \(supervisor.name) 切断。请先查看当前共享目录里已有的有效文件，不要重复弯路，按以下目标与纠偏建议推进：

        【原始目标】
        \(wd.originalGoal)

        【监工 \(supervisor.name) 纠偏建议】
        \(verdict.correction)
        """

        enqueueRoomJob(roomId) { [self] chain in
            guard let room = rooms.first(where: { $0.id == roomId }), room.openDecisionIDs.isEmpty,
                  let current = room.watchdog, current.isEnabled,
                  current.targetAgentId == target.id, current.supervisorAgentId == supervisor.id,
                  current.restartsUsed >= used + 1 else { return }
            await executeTurn(roomId: roomId, agent: target, instruction: restartPrompt,
                              isRelay: true, forceNewSession: true, reviewState: nil, chain: chain,
                              usagePurpose: .watchdogRestart)
        }
    }
}
