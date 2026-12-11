import Foundation

extension OrchestratorStore {
    // MARK: - Sending Messages, Explicit Review Detection & @Mention / Auto-Relay Routing

    public func sendUserMessage(_ rawText: String) {
        sendUserMessage(rawText, todoAssignment: nil)
    }

    public func sendUserMessage(_ rawText: String, todoAssignment: (UUID, AgentConfig)?) {
        guard canModifyData else { return }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = currentRoomIndex else { return }

        // Auto-title fresh rooms from first user message
        if rooms[idx].title == "新任务" || rooms[idx].title == "欢迎工作台" {
            let cleanTitle = trimmed
                .replacingOccurrences(of: #"@\S+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTitle.isEmpty {
                rooms[idx].title = String(cleanTitle.prefix(16))
            }
        }

        let userMsg = ChatMessage(
            senderType: .user,
            agentId: nil,
            senderName: "我",
            content: trimmed
        )
        rooms[idx].messages.append(userMsg)
        rooms[idx].updatedAt = Date()
        persistImmediatelyAsync()

        let roomId = rooms[idx].id

        // 1. Implicit Watchdog setup from natural chat (e.g. "@neon 做项目；@gpt 每隔1小时检查死循环")
        if todoAssignment == nil, let proposal = WatchdogService.detectWatchdogProposal(
            in: trimmed,
            roomId: roomId,
            agents: agents
        ) {
            watchdogProposals[roomId] = proposal
            if let target = agents.first(where: { $0.id == proposal.targetAgentId }) {
                enqueueRoomJob(roomId, userMessageID: userMsg.id) { [self] chain in
                    await executeTurn(
                        roomId: roomId,
                        agent: target,
                        instruction: trimmed,
                        isRelay: false,
                        forceNewSession: false,
                        reviewState: nil,
                        chain: chain
                    )
                }
                return
            }
        }

        // 2. Parse explicit @mentions
        let mentionedAgents = todoAssignment.map { [$0.1] } ?? ControlProtocolParser.mentionedAgents(in: trimmed, candidates: agents, broadcast: currentRoomMembers)

        // 3. Detect explicit review/audit prompt (e.g. "@gpt 审查 @neon" / "@gpt 帮我检查")
        //    Routes to the reviewing supervisor and activates the implicit Dynamic Island review pill!
        if todoAssignment == nil, let explicitReview = WatchdogService.detectExplicitReview(
            in: trimmed,
            mentionedAgents: mentionedAgents,
            allAgents: agents,
            recentMessages: rooms[idx].messages
        ) {
            let reviewState = ActiveReviewState(
                roomId: roomId,
                kind: .explicitReview,
                supervisorAgentId: explicitReview.supervisor.id,
                supervisorName: explicitReview.supervisor.name,
                targetAgentId: explicitReview.target?.id,
                targetName: explicitReview.target?.name ?? "当前任务",
                accent: explicitReview.supervisor.accent,
                stageLabel: "正在审阅改动与输出"
            )
            enqueueRoomJob(roomId, userMessageID: userMsg.id) { [self] chain in
                await executeTurn(
                    roomId: roomId,
                    agent: explicitReview.supervisor,
                    instruction: trimmed,
                    isRelay: false,
                    forceNewSession: false,
                    reviewState: reviewState,
                    chain: chain
                )
            }
            return
        }

        // 4. Explicit assignments stay fixed; a message to the room follows its lead when dispatched.
        guard !mentionedAgents.isEmpty || orchestrator(in: rooms[idx]) != nil else {
            showToast("请先启用至少一位 AI 成员")
            return
        }
        if !mentionedAgents.isEmpty {
            // Ensure explicitly @mentioned agents are registered in this room's visible roster
            var currentIds = members(in: rooms[idx]).map(\.id)
            var rosterChanged = false
            for t in mentionedAgents where !currentIds.contains(t.id) {
                currentIds.append(t.id)
                rosterChanged = true
            }
            if rosterChanged {
                rooms[idx].memberIds = currentIds
                pinRoomOrchestrator(at: idx)
                persistImmediatelyAsync()
            }
        }

        // 5. If user explicitly sent a numbered multi-step assignment with >=2 known @handles,
        //    populate the floating Todo board immediately (instead of waiting for a later orchestrator turn).
        if todoAssignment == nil {
            let existingTodos = rooms[idx].todos ?? []
            let canReplaceExisting = existingTodos.isEmpty || existingTodos.allSatisfy { $0.status == .done }
            if canReplaceExisting {
                let rosterHandles = Set(members(in: rooms[idx]).map { $0.handle.lowercased() })
                let userPlan = ControlProtocolParser.extractNaturalNumberedPlan(from: trimmed, knownHandles: rosterHandles)
                if userPlan.count >= 2 {
                    rooms[idx].todos = userPlan
                    persistImmediatelyAsync()
                    queueTodoMirror(userPlan, room: rooms[idx])
                }
            }
        }

        enqueueRoomJob(roomId, userMessageID: userMsg.id) { [self] chain in
            let targets: [AgentConfig]
            if mentionedAgents.isEmpty {
                guard let room = rooms.first(where: { $0.id == roomId }),
                      let leader = orchestrator(in: room) else {
                    showToast("请先启用至少一位 AI 成员")
                    return
                }
                targets = [leader]
            } else {
                targets = mentionedAgents
            }
            for target in targets {
                if chain.cancelled { break }
                // Deduplicate: if an earlier agent already handed off to this target via [[NEXT]] relay,
                // never re-run the same target a second time for the same user message!
                if chain.visitedAgentIds.contains(target.id) { continue }
                await executeTurn(
                    roomId: roomId,
                    agent: target,
                    instruction: trimmed,
                    isRelay: false,
                    forceNewSession: false,
                    reviewState: nil,
                    chain: chain,
                    todoItemID: todoAssignment?.0
                )
            }
        }
    }

    public func stopCurrentRoomRuns() {
        guard let room = currentRoom else { return }
        cancelAllRuns(in: room.id)
        showToast("正在停止当前任务")
    }

    func cancelAllRuns(in roomId: UUID, includeFileJobs: Bool = false) {
        roomJobs.removeAll { $0.roomId == roomId && ($0.canStop || includeFileJobs) }
        if let job = runningJobs[roomId], job.canStop || includeFileJobs {
            job.chain.cancelled = true
        }
        for handle in activeHandles.values where handle.roomId == roomId {
            handle.cancel()
        }
        watchdogChecks[roomId]?.cancel()
        updateOccupiedRooms()
    }

    // MARK: - Core Agent Execution + Explicit [[NEXT: @handle | ...]] Relay

    func executeTurn(
        roomId: UUID,
        agent requestedAgent: AgentConfig,
        instruction: String,
        isRelay: Bool,
        forceNewSession: Bool,
        reviewState: ActiveReviewState?,
        chain: RunChain,
        usagePurpose: UsagePurpose = .conversation,
        todoItemID: UUID? = nil,
        reviewSourceReplyID: UUID? = nil
    ) async {
        guard canModifyData, !chain.cancelled, await workspace.flushChatBeforeRunning(),
              canModifyData, !chain.cancelled, let rIdx = rooms.firstIndex(where: { $0.id == roomId }),
              let agent = agents.first(where: { $0.id == requestedAgent.id && $0.isEnabled }) else { return }
        let queuedRequestIndex = chain.locateUserMessage(in: rooms[rIdx].messages)
        guard chain.userMessageID == nil || queuedRequestIndex != nil else { return }
        chain.visitedAgentIds.insert(agent.id)
        let configurationRevision = configurationRevisions[agent.id, default: 0]
        let effectivePermission = permissionMode

        // 1. Instant UI feedback (<1ms on MainActor) before any background filesystem/git prep
        let msgId = UUID()
        let initialModelId = effectiveModelDisplay(for: agent).rawId
        let initialEffort = effectiveReasoningEffortDisplay(for: agent).rawLevel
        let placeholder = ChatMessage(
            id: msgId,
            senderType: .agent,
            agentId: agent.id,
            senderName: agent.name,
            content: "",
            activities: [],
            isStreaming: true,
            resolvedModel: initialModelId.isEmpty ? nil : initialModelId,
            resolvedReasoningEffort: initialEffort.isEmpty ? nil : initialEffort,
            sourceUserMessageID: chain.userMessageID
        )
        let live = LiveChatMessage(placeholder, roomId: roomId)
        liveMessages[msgId] = live
        rooms[rIdx].messages.append(placeholder)
        persistImmediatelyAsync()
        setRuntime(.thinking(startedAt: Date(), latestActivity: reviewState?.stageLabel ?? (isRelay ? "已接单处理中..." : "准备中...")),
                   agentId: agent.id, roomId: roomId)
        if let reviewState { reviewsByRoom[roomId] = reviewState }

        let handleKey = "\(roomId.uuidString)-\(agent.id)"
        let handle = ActiveRunHandle(agentId: agent.id, roomId: roomId)
        activeHandles[handleKey] = handle
        let runIdentity = ObjectIdentifier(handle)
        defer {
            liveMessages.removeValue(forKey: msgId)
            invalidatedSessionRuns.remove(runIdentity)
            if activeHandles[handleKey] === handle { activeHandles.removeValue(forKey: handleKey) }
            if let reviewState, reviewsByRoom[roomId]?.id == reviewState.id { reviewsByRoom.removeValue(forKey: roomId) }
        }

        let roomSnapshot = rooms[rIdx]
        let roomRoster = members(in: roomSnapshot)
        let roomDir = await workspace.ensureRoomReady(for: roomSnapshot, agents: roomRoster)
        await workspace.syncRoomInfrastructureAsync(at: roomDir, agents: roomRoster)
        let writeAccess = reviewState == nil && effectivePermission != .safe && agent.driver != .openAIAPI
        let checkpoint: WorkspaceHistory.Round?
        do {
            checkpoint = writeAccess && !handle.isCancelled ? try await workspace.beginRound(in: roomSnapshot) : nil
        } catch {
            if let index = rooms.firstIndex(where: { $0.id == roomId }),
               let message = rooms[index].messages.firstIndex(where: { $0.id == msgId }) {
                let detail = "无法建立本轮恢复点：\(error.localizedDescription)"
                rooms[index].messages[message].content = detail
                rooms[index].messages[message].isStreaming = false
                rooms[index].messages[message].isError = true
                setRuntime(.error(detail), agentId: agent.id, roomId: roomId)
                persistImmediatelyAsync()
            }
            return
        }
        let visibleFiles = await workspace.listVisibleFilesAsync(in: roomSnapshot)
        let workspaceBrief = await workspace.readWorkspaceBriefAsync(in: roomSnapshot)
        let taskInstruction = todoItemID.map { id in
            "\(instruction)\n只有实际完成该步骤后，才在回复末尾单独写 [[TODO-DONE: \(id.uuidString)]]（如需接力给下一位同事，另起一行写 [[NEXT: @handle | 任务与文件]]）。只汇报进度或需要补资料时不要写该标记。"
        } ?? instruction
        let contextKey = ConversationKey(roomID: roomId, agentID: agent.id)
        let promptContext = PromptContextBuilder.Context(files: visibleFiles, brief: workspaceBrief, todos: roomSnapshot.todos)
        let reviewEvidence = reviewState.map {
            ReviewEvidence(review: $0, responseID: reviewSourceReplyID, room: roomSnapshot, instruction: instruction)
        }
        let reviewPrompt: String?
        if let reviewState, let reviewEvidence {
            let changes = await reviewFileChanges(for: reviewEvidence.subject, in: roomSnapshot)
            reviewPrompt = reviewEvidence.prompt(targetName: reviewState.targetName, changes: changes)
        } else {
            reviewPrompt = nil
        }
        let preparationOrchestrator = rooms.first(where: { $0.id == roomId }).flatMap { orchestrator(in: $0) }
        let preparingAsOrchestrator = preparationOrchestrator?.id == agent.id
        var recalledHistory = preparingAsOrchestrator && !handle.isCancelled
            ? await galaxy.recallContextBlockAsync(for: instruction, currentRoomId: roomId) : nil
        let canonicalRoomDir = SessionBindingValidator.canonicalDirectory(roomDir)
        let existingBinding = await validatedSessionBinding(
            roomID: roomId, agent: agent, directory: canonicalRoomDir,
            configurationRevision: configurationRevision, runIdentity: runIdentity, forceNew: forceNewSession
        )
        let existingSessionId = existingBinding?.sessionId
        let globalMemory = existingSessionId == nil ? await workspace.readGlobalMemoryAsync() : ""
        if existingSessionId == nil && !preparingAsOrchestrator && !handle.isCancelled {
            recalledHistory = await galaxy.recallContextBlockAsync(for: instruction, currentRoomId: roomId)
        }
        let previousContext = deliveredContext[contextKey].flatMap { $0.sessionID == existingSessionId ? $0 : nil }
        let roomAtDispatch = rooms.first(where: { $0.id == roomId }) ?? roomSnapshot
        let currentOrchestrator = orchestrator(in: roomAtDispatch)
        let isOrchestrator = currentOrchestrator?.id == agent.id
        let compiledPrompt = PromptContextBuilder.build(
            for: agent,
            room: roomSnapshot,
            roster: members(in: roomAtDispatch),
            instruction: taskInstruction,
            context: promptContext,
            previousContext: previousContext,
            globalMemory: globalMemory,
            recalledHistory: recalledHistory,
            currentOrchestrator: currentOrchestrator,
            hasExistingSession: existingSessionId != nil,
            queuedRequestIndex: queuedRequestIndex,
            includeRequestInHistory: isRelay,
            reviewPrompt: reviewPrompt
        )

        let events = PendingChatEvents()
        if !handle.isCancelled {
            setRuntime(.thinking(startedAt: handle.startedAt, latestActivity: "执行中..."), agentId: agent.id, roomId: roomId)
        }
        let streamUpdate = Task { [weak self, weak live] in
            let clock = ContinuousClock()
            var saveAt = clock.now.advanced(by: .seconds(2))
            var dirty = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let live else { return }
                let batch = events.drain()
                dirty = dirty || !batch.text.isEmpty || !batch.thinking.isEmpty || !batch.activities.isEmpty
                live.append(batch)
                if dirty && clock.now >= saveAt {
                    self?.persistImmediatelyAsync()
                    dirty = false
                    saveAt = clock.now.advanced(by: .seconds(2))
                }
            }
        }
        var result = await runner.run(
            agent: agent, prompt: compiledPrompt, workingDirectory: canonicalRoomDir, sessionId: existingSessionId,
            readOnly: reviewState != nil, permissionMode: effectivePermission, handle: handle,
            onStreamDelta: { events.append(text: $0) },
            onActivity: { events.append(activity: $0) },
            onThinkingDelta: { events.append(thinking: $0) },
            onUsageUpdate: { events.update(usage: $0) }
        )
        recordUsageEntry(roomId: roomId, roomTitle: roomSnapshot.title, agent: agent,
                         resolvedModelId: result.resolvedModel, usage: result.usage,
                         durationSeconds: result.durationSeconds, purpose: usagePurpose)
        streamUpdate.cancel()
        live.append(events.drain())

        var changedCards: [FileCardItem] = []
        var fileChanges: [WorkspaceHistory.Change] = []
        var recordedWorkspaceChanges: [ReviewFileChange]?
        if let checkpoint {
            do {
                let finished = try await workspace.finishRound(checkpoint, in: roomSnapshot)
                changedCards = finished.cards
                fileChanges = finished.changes
                recordedWorkspaceChanges = fileChanges.map(ReviewFileChange.init)
            } catch {
                result.errorKind = .generic
                result.errorMessage = "本轮文件未完成核对，已保留恢复点：\(error.localizedDescription)"
            }
        }

        let (textWithoutTodo, parsedTodos) = ControlProtocolParser.parseTodoBlock(from: result.finalText)
        let trailingControls = ControlProtocolParser.parseTrailingControls(from: textWithoutTodo, todoItemID: todoItemID)
        let relayDirective = trailingControls.relayDirective
        let explicitlyCompleted = trailingControls.explicitlyCompleted
        let cleanText = trailingControls.cleanedText
        var diskTodos: [TaskTodoItem]?
        let todoFileChanged = fileChanges.contains { $0.path == "notes/TODO.md" }
        if parsedTodos == nil, result.errorKind == .none,
           todoFileChanged {
            diskTodos = await workspace.readWorkspaceTodoAsync(in: roomSnapshot)
        }

        if activeHandles[handleKey] === handle { activeHandles.removeValue(forKey: handleKey) }
        guard let finalRoomIdx = rooms.firstIndex(where: { $0.id == roomId }),
              let finalMsgIdx = rooms[finalRoomIdx].messages.firstIndex(where: { $0.id == msgId }) else { return }
        var acceptedRelay: (directive: RelayDirective, target: AgentConfig)?
        var relayRejection: String?
        if let relayDirective, result.errorKind == .none, !chain.cancelled, !handle.isCancelled {
            if chain.hops >= chain.maxHops {
                relayRejection = "已达到自动接力上限（\(chain.maxHops) 跳），已暂停派发给 @\(relayDirective.targetHandle)。"
            } else if let target = ControlProtocolParser.findAgent(byHandle: relayDirective.targetHandle, in: members(in: rooms[finalRoomIdx])),
                      target.id != agent.id {
                if let reason = automaticRelayBlockReason(agentId: target.id, roomId: roomId, now: Date()) {
                    relayRejection = "自动接力暂缓。@\(target.handle)\(reason)，可以手动 @\(target.handle) 重试或换一位同事。"
                } else {
                    acceptedRelay = (relayDirective, target)
                }
            } else {
                relayRejection = "未派发给 @\(relayDirective.targetHandle)。接力需要由当前房间的另一位启用成员接手。"
            }
        }
        rooms[finalRoomIdx].messages[finalMsgIdx].activities = live.message.activities

        let todosBefore = rooms[finalRoomIdx].todos
        var relayedTodoItemID: UUID?
        if result.errorKind == .none, !chain.cancelled {
            let existing = rooms[finalRoomIdx].todos ?? []
            var plan = existing
            if let update = parsedTodos ?? diskTodos, update.count >= 2 || !existing.isEmpty {
                plan = TaskTodoItem.merging(update, into: existing, replacingPlan: diskTodos != nil || update.count >= 2)
            } else if isOrchestrator, todoItemID == nil {
                let knownHandles = Set(roomRoster.map { $0.handle.lowercased() })
                let inferred = ControlProtocolParser.extractNaturalNumberedPlan(from: cleanText, knownHandles: knownHandles)
                // Passively inferred steps can start a plan. They cannot rewrite an existing plan.
                if inferred.count >= 2, existing.isEmpty {
                    plan = inferred
                }
            }
            if explicitlyCompleted, let todoItemID, let item = plan.firstIndex(where: { $0.id == todoItemID }) {
                plan[item].status = .done
            }
            if let nextHandle = acceptedRelay?.target.handle.lowercased() {
                let nextSteps = plan.indices.filter {
                    plan[$0].assigneeHandle?.lowercased() == nextHandle && plan[$0].status != .done
                }
                if nextSteps.count == 1, let next = nextSteps.first {
                    plan[next].status = .inProgress
                    relayedTodoItemID = plan[next].id
                }
            }
            if plan != existing {
                rooms[finalRoomIdx].todos = plan
                if !todoFileChanged {
                    queueTodoMirror(plan, room: rooms[finalRoomIdx])
                }
            }
        }

        if let checkpoint, !fileChanges.isEmpty {
            if rooms[finalRoomIdx].checkpointTurns == nil { rooms[finalRoomIdx].checkpointTurns = [:] }
            rooms[finalRoomIdx].checkpointTurns?[checkpoint.id] = CheckpointChatTurn(
                replyID: msgId, userMessageID: chain.userMessageID, todosBefore: todosBefore,
                todosAfter: rooms[finalRoomIdx].todos
            )
            if currentRoom?.id == roomId { refreshCanUndoForCurrentRoom() }
        }

        rooms[finalRoomIdx].messages[finalMsgIdx].isStreaming = false
        rooms[finalRoomIdx].messages[finalMsgIdx].durationSeconds = result.durationSeconds
        rooms[finalRoomIdx].messages[finalMsgIdx].fileCards = changedCards
        rooms[finalRoomIdx].messages[finalMsgIdx].workspaceChanges = recordedWorkspaceChanges
        let finalThinking = result.thinkingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalThinking.isEmpty {
            rooms[finalRoomIdx].messages[finalMsgIdx].thinkingContent = finalThinking.count > 8000
                ? String(finalThinking.suffix(8000))
                : finalThinking
        } else if let liveThink = live.message.thinkingContent?.trimmingCharacters(in: .whitespacesAndNewlines), !liveThink.isEmpty {
            rooms[finalRoomIdx].messages[finalMsgIdx].thinkingContent = liveThink
        }
        if let actualModel = result.resolvedModel, !actualModel.isEmpty {
            rooms[finalRoomIdx].messages[finalMsgIdx].resolvedModel = actualModel
        }
        if let actualEffort = result.resolvedReasoningEffort, !actualEffort.isEmpty {
            rooms[finalRoomIdx].messages[finalMsgIdx].resolvedReasoningEffort = actualEffort
        }
        if let usage = result.usage, usage.hasData {
            rooms[finalRoomIdx].messages[finalMsgIdx].usage = usage
        }

        if result.errorKind != .none {
            let finishedAt = Date()
            let wasCancelled = chain.cancelled || handle.isCancelled || result.errorKind == .cancelled
            let retryAt = !wasCancelled && result.errorKind == .rateLimited ? finishedAt.addingTimeInterval(600) : nil
            if !wasCancelled {
                recordAutomaticRelayOutcome(result.errorKind, key: contextKey, at: finishedAt, retryAt: retryAt)
            }
            rooms[finalRoomIdx].messages[finalMsgIdx].isError = (result.errorKind != .cancelled)
            let errNote = result.errorMessage ?? "执行中断"
            if cleanText.isEmpty {
                rooms[finalRoomIdx].messages[finalMsgIdx].content = errNote
            } else {
                rooms[finalRoomIdx].messages[finalMsgIdx].content = cleanText + "\n\n> \(errNote)"
            }
            if let retryAt {
                setRuntime(.rateLimited(retryAt: retryAt, detail: errNote), agentId: agent.id, roomId: roomId)
            } else if result.errorKind == .cancelled {
                setRuntime(.idle, agentId: agent.id, roomId: roomId)
            } else {
                setRuntime(.error(errNote), agentId: agent.id, roomId: roomId)
            }
            persistImmediatelyAsync()
            if checkpoint != nil { refreshGalaxyIndexInBackground(roomId: roomId) }
            return
        }

        let silentEmptyTurn = cleanText.isEmpty && fileChanges.isEmpty && relayDirective == nil && !explicitlyCompleted && parsedTodos == nil
        if silentEmptyTurn {
            if !chain.cancelled, !handle.isCancelled {
                recordAutomaticRelayOutcome(.generic, key: contextKey, at: Date())
            }
            let note = "本轮未收到有效回复且工作区无文件变动（可能被工具权限拦截、上下文超限或上游静默中断），建议重试或切换同事。"
            rooms[finalRoomIdx].messages[finalMsgIdx].isError = true
            rooms[finalRoomIdx].messages[finalMsgIdx].content = note
            rooms[finalRoomIdx].updatedAt = Date()
            setRuntime(.error(note), agentId: agent.id, roomId: roomId)
            persistImmediatelyAsync()
            return
        }

        if !chain.cancelled, !handle.isCancelled {
            recordAutomaticRelayOutcome(.none, key: contextKey, at: Date())
        }
        if configurationRevision == configurationRevisions[agent.id, default: 0], !chain.cancelled, !handle.isCancelled,
           !invalidatedSessionRuns.contains(runIdentity), rooms[finalRoomIdx].sessionBindings?[agent.id] == existingBinding,
           members(in: rooms[finalRoomIdx]).contains(where: { $0.id == agent.id }),
           let sessionID = result.sessionId,
           let binding = SessionBindingValidator.binding(sessionID: sessionID, agent: agent,
                                                        workingDirectory: canonicalRoomDir, previous: existingBinding) {
            rooms[finalRoomIdx].setSessionBinding(binding, for: agent.id)
            deliveredContext[contextKey] = PromptContextBuilder.Delivery(sessionID: sessionID, responseID: msgId, values: promptContext)
        }
        let storedText = cleanText.isEmpty ? (relayRejection ?? "（已完成操作，未输出额外文本）") : cleanText
        rooms[finalRoomIdx].messages[finalMsgIdx].content = storedText
        if !chain.cancelled, !handle.isCancelled {
            rooms[finalRoomIdx].messages[finalMsgIdx].reviewReceipt = reviewEvidence?.receipt
        }
        rooms[finalRoomIdx].messages[finalMsgIdx].relayTarget = acceptedRelay?.target.handle
        if let relayRejection, !cleanText.isEmpty {
            rooms[finalRoomIdx].messages.append(ChatMessage(
                senderType: .system, agentId: nil, senderName: "接力保护", content: relayRejection
            ))
        }
        rooms[finalRoomIdx].updatedAt = Date()
        setRuntime(.idle, agentId: agent.id, roomId: roomId)
        persistImmediatelyAsync()
        refreshGalaxyIndexInBackground(roomId: roomId)
        maybeAutoSummarizeRoomTitle(roomId: roomId, fallbackAgent: agent)

        if let acceptedRelay, !chain.cancelled, !handle.isCancelled {
            let (relay, nextAgent) = acceptedRelay
            chain.hops += 1

            // Keep the review banner and the user's selected write policy for mixed editing requests.
            let relayLower = relay.instruction.lowercased()
            let hasReviewVerb = ["审查", "审阅", "复核", "审计", "检查", "验收", "review", "audit"].contains(where: { relayLower.contains($0) })
            let hasWriteVerb = ["修订", "修改", "更新", "写入", "合并", "补全", "落盘", "改写", "直接改", "fix", "edit", "update", "write"].contains(where: { relayLower.contains($0) })
            let isRelayReview = hasReviewVerb && !hasWriteVerb
            let relayReviewState: ActiveReviewState? = isRelayReview ? ActiveReviewState(
                roomId: roomId,
                kind: .explicitReview,
                supervisorAgentId: nextAgent.id,
                supervisorName: nextAgent.name,
                targetAgentId: agent.id,
                targetName: agent.name,
                accent: nextAgent.accent,
                stageLabel: "正在审阅 \(agent.name) 的产出"
            ) : nil

            await executeTurn(
                roomId: roomId,
                agent: nextAgent,
                instruction: "（由 \(agent.name) 派单）\(relay.instruction)",
                isRelay: true,
                forceNewSession: false,
                reviewState: relayReviewState,
                chain: chain,
                todoItemID: relayedTodoItemID,
                reviewSourceReplyID: relayReviewState == nil ? nil : msgId
            )
        }
    }

    // MARK: - Automatic Background Room Title Summarization (Aligned with ChatGPT / agy)

    private static let placeholderTitleKeywords: [String] = [
        "待明确", "未明确", "待确认", "具体任务", "打招呼", "问候", "寒暄", "新任务", "欢迎工作台", "暂无"
    ]

    private static let pureGreetingWords: Set<String> = [
        "你好", "您好", "哈喽", "嗨", "在吗", "在不在", "测试", "test", "hi", "hello", "hey", "ok", "好的", "嗯", "收到"
    ]

    private func isPlaceholderTitle(_ title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.count <= 2 { return true }
        if Self.pureGreetingWords.contains(t.lowercased()) { return true }
        return Self.placeholderTitleKeywords.contains(where: { t.contains($0) })
    }

    private func substantiveUserMessages(in messages: [ChatMessage]) -> [String] {
        messages.compactMap { msg -> String? in
            guard msg.senderType == .user else { return nil }
            let stripped = msg.content
                .replacingOccurrences(of: #"@([A-Za-z0-9_\-\u4e00-\u9fa5]+)"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            guard stripped.count >= 6 else { return nil }
            if Self.pureGreetingWords.contains(stripped.lowercased()) { return nil }
            return msg.content
        }
    }

    private func maybeAutoSummarizeRoomTitle(roomId: UUID, fallbackAgent: AgentConfig) {
        guard canModifyData else { return }
        guard automaticTitles[roomId] == nil,
              let idx = rooms.firstIndex(where: { $0.id == roomId }) else { return }

        // Allow re-summarizing if a previous greeting-only turn left a placeholder title like "待明确具体任务"
        let titleStillNeedsSummary = rooms[idx].hasAutoTitled != true || isPlaceholderTitle(rooms[idx].title)
        guard titleStillNeedsSummary else { return }

        let meaningfulUsers = substantiveUserMessages(in: rooms[idx].messages)
        let agentMsgs = rooms[idx].messages.filter { $0.senderType == .agent && !$0.isError && !$0.isStreaming && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        // Don't lock title on pure greeting ("你好" / "@dsfree"); wait until a real task prompt exists!
        guard !meaningfulUsers.isEmpty, !agentMsgs.isEmpty else { return }

        // Mark optimistically while running; if output is still a placeholder we'll unlock it below
        rooms[idx].hasAutoTitled = true
        let roomSnapshot = rooms[idx]

        let userSnippet = meaningfulUsers.suffix(3).map { String($0.prefix(220)) }.joined(separator: "\n")
        let replySnippet = String((agentMsgs.last?.content ?? "").prefix(360))

        let titlePrompt = """
        请根据以下对话中的核心任务，总结一个简洁精准的中文任务标题。
        严格要求：
        1. 长度控制在 4 到 12 个汉字（英文专有名词可保留）；
        2. 直指核心任务主题（例如「商铺开业筹备清单」「保安劳动合同起草」），禁止输出“待明确具体任务”“打招呼”“新任务”等空泛词；
        3. 只输出标题纯文本，不要任何引号、书名号、句号、序号或解释。

        【用户核心需求】
        \(userSnippet)

        【AI 回复】
        \(replySnippet)
        """

        let handle = ActiveRunHandle(agentId: "_auto_titler", roomId: roomId)
        automaticTitles[roomId] = handle
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let roomDir = self.workspace.roomDirectory(for: roomSnapshot)

            // Prefer zero-cost local opencode free model when available so we never burn Neon/GPT quota
            let summarizer: AgentConfig
            if EnvironmentResolver.shared.resolveBinary(for: .opencodeCLI, overridePath: "") != nil {
                summarizer = AgentConfig(
                    id: "_auto_titler",
                    name: "AutoTitler",
                    handle: "titler",
                    roleSummary: "",
                    driver: .opencodeCLI,
                    binaryPath: "",
                    modelId: "opencode/deepseek-v4.1-flash-free",
                    reasoningEffort: "low",
                    apiBaseURL: "",
                    apiKey: "",
                    customCommandTemplate: "",
                    accent: .indigo,
                    canBeOrchestrator: false,
                    isEnabled: true
                )
            } else {
                var light = fallbackAgent
                light.reasoningEffort = "low"
                summarizer = light
            }

            let res = await self.runner.run(
                agent: summarizer,
                prompt: titlePrompt,
                workingDirectory: roomDir,
                sessionId: nil,
                readOnly: true,
                permissionMode: .safe,
                handle: handle,
                onStreamDelta: { _ in },
                onActivity: { _ in }
            )

            await MainActor.run {
                self.recordUsageEntry(roomId: roomId, roomTitle: roomSnapshot.title, agent: summarizer,
                                      resolvedModelId: res.resolvedModel, usage: res.usage,
                                      durationSeconds: res.durationSeconds, purpose: .title)
                if self.automaticTitles[roomId] === handle { self.automaticTitles.removeValue(forKey: roomId) }
            }
            guard res.errorKind == .none, !handle.isCancelled else {
                await MainActor.run { [weak self] in
                    if let self, let rIdx = self.rooms.firstIndex(where: { $0.id == roomId }) {
                        self.rooms[rIdx].hasAutoTitled = false
                    }
                }
                return
            }
            let cleaned = Self.sanitizeGeneratedTitle(res.finalText)
            guard cleaned.count >= 2 else {
                await MainActor.run { [weak self] in
                    if let self, let rIdx = self.rooms.firstIndex(where: { $0.id == roomId }) {
                        self.rooms[rIdx].hasAutoTitled = false
                    }
                }
                return
            }

            await MainActor.run { [weak self] in
                guard let self, let rIdx = self.rooms.firstIndex(where: { $0.id == roomId }) else { return }
                if self.isPlaceholderTitle(cleaned) {
                    self.rooms[rIdx].hasAutoTitled = false
                    return
                }
                self.rooms[rIdx].title = cleaned
                self.rooms[rIdx].hasAutoTitled = true
                var updatedLedger = false
                for uIdx in self.usageEntries.indices where self.usageEntries[uIdx].roomId == roomId {
                    self.usageEntries[uIdx].roomTitle = cleaned
                    updatedLedger = true
                }
                if updatedLedger {
                    self.workspace.saveUsageLedgerAsync(self.usageEntries)
                }
                self.persistImmediatelyAsync()
                self.refreshGalaxyIndexInBackground(roomId: roomId)
            }
        }
    }

    private nonisolated static func sanitizeGeneratedTitle(_ raw: String) -> String {
        let firstLine = raw
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""

        var cleaned = firstLine
        for prefix in ["标题：", "标题:", "任务标题：", "任务标题:", "# ", "## ", "- ", "• "] {
            if cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
        }

        let trimChars = CharacterSet(charactersIn: "\"'“”‘’《》「」【】*`。.!！?？:：;； ")
        cleaned = cleaned.trimmingCharacters(in: trimChars)

        if cleaned.count > 18 {
            cleaned = String(cleaned.prefix(18))
        }
        return cleaned
    }

    private func validatedSessionBinding(
        roomID: UUID, agent: AgentConfig, directory: URL, configurationRevision: Int,
        runIdentity: ObjectIdentifier, forceNew: Bool
    ) async -> AgentSessionBinding? {
        guard !invalidatedSessionRuns.contains(runIdentity),
              let index = rooms.firstIndex(where: { $0.id == roomID }) else { return nil }
        let binding = rooms[index].sessionBindings?[agent.id]
        let legacyID = rooms[index].agentSessions[agent.id]
        guard binding != nil || legacyID != nil else { return nil }
        if forceNew {
            clearRoomSession(for: agent.id, at: index, invalidatingActiveRun: false)
            persistImmediatelyAsync()
            return nil
        }

        let decision = await SessionBindingValidator.validate(binding, legacyID: legacyID, agent: agent,
                                                              workingDirectory: directory)
        // A model change or session reset may have happened during the read-only database probe.
        guard configurationRevision == configurationRevisions[agent.id, default: 0],
              !invalidatedSessionRuns.contains(runIdentity),
              let currentIndex = rooms.firstIndex(where: { $0.id == roomID }),
              rooms[currentIndex].sessionBindings?[agent.id] == binding,
              rooms[currentIndex].agentSessions[agent.id] == legacyID else { return nil }
        switch decision {
        case .newSession:
            return nil
        case .resume(let confirmed):
            return confirmed
        case .discard(let reason):
            clearRoomSession(for: agent.id, at: currentIndex, invalidatingActiveRun: false)
            persistImmediatelyAsync()
            NSLog("CrackCrew discarded an invalid session binding (%@).", reason.rawValue)
            return nil
        }
    }

    private func reviewFileChanges(for subject: ChatMessage?, in room: TaskRoom) async -> [ReviewFileChange]? {
        guard let subject else { return nil }
        if let changes = subject.workspaceChanges { return changes }
        // Older releases stored file cards, which exclude deletes. Only trust a Git preview tied to this reply.
        if room.checkpointTurns?.values.contains(where: { $0.replyID == subject.id }) == true,
           let preview = try? await workspace.previewLastRoundUndoAsync(in: room),
           checkpointTurn(preview, in: room)?.replyID == subject.id {
            return preview.changes.map(ReviewFileChange.init)
        }
        guard !subject.fileCards.isEmpty else { return nil }
        return subject.fileCards.map { ReviewFileChange(path: $0.relativePath, kind: .recorded) }
    }

    public func findAgent(byHandle raw: String) -> AgentConfig? {
        ControlProtocolParser.findAgent(byHandle: raw, in: agents)
    }

    private func recordAutomaticRelayOutcome(_ result: RunnerErrorKind, key: ConversationKey, at now: Date,
                                             retryAt: Date? = nil) {
        switch result {
        case .none:
            automaticRelayFailures.removeValue(forKey: key)
        case .cancelled:
            break
        default:
            automaticRelayFailures[key, default: AutomaticRelayFailures()].record(at: now, retryAt: retryAt)
        }
    }

    private func automaticRelayBlockReason(agentId: String, roomId: UUID, now: Date) -> String? {
        if case let .rateLimited(retryAt, _) = runtimeByRoom[roomId]?[agentId], let retryAt, retryAt > now {
            return "暂处于限流冷却"
        }
        return automaticRelayFailures[ConversationKey(roomID: roomId, agentID: agentId)]?.reason(at: now)
    }
}

struct AutomaticRelayFailures {
    private let cooldown: TimeInterval = 180
    private var mostRecentFailure: Date?
    private var consecutiveFailures = 0
    private var rateLimitedUntil: Date?

    mutating func record(at now: Date, retryAt: Date?) {
        if let mostRecentFailure, now.timeIntervalSince(mostRecentFailure) < cooldown {
            consecutiveFailures = 2
        } else {
            consecutiveFailures = 1
        }
        mostRecentFailure = now
        if let retryAt {
            rateLimitedUntil = max(rateLimitedUntil ?? .distantPast, retryAt)
        }
    }

    func reason(at now: Date) -> String? {
        if let rateLimitedUntil, rateLimitedUntil > now { return "暂处于限流冷却" }
        if consecutiveFailures >= 2, let mostRecentFailure, now.timeIntervalSince(mostRecentFailure) < cooldown {
            return "近期连续运行失败"
        }
        return nil
    }
}
