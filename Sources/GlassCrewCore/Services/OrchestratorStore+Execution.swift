import Foundation

extension OrchestratorStore {
    // MARK: - Sending Messages, Explicit Review Detection & @Mention / Auto-Relay Routing

    @discardableResult
    public func sendUserMessage(_ rawText: String) -> Bool {
        sendUserMessage(rawText, todoAssignment: nil)
    }

    @discardableResult
    public func sendUserMessage(_ rawText: String, todoAssignment: (UUID, AgentConfig)?) -> Bool {
        guard canModifyData else { return false }
        let trimmed = rawText.trimmingCharacters(in: .newlines)
        guard !trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let idx = currentRoomIndex else { return false }

        if let hold = inputHoldReason(in: rooms[idx].id) {
            showToast(hold + "。草稿已保留。")
            return false
        }
        let roster = members(in: rooms[idx])
        guard !roster.isEmpty else {
            showToast("本群没有可用成员，请先启用或邀请成员。草稿已保留。")
            return false
        }
        let mentionedAgents: [AgentConfig]
        if let todoAssignment {
            mentionedAgents = [todoAssignment.1]
        } else {
            let routing = MessageSyntax.route(trimmed, candidates: agents, broadcast: roster, includeDisabled: true)
            if let warning = routing.warning {
                showToast(warning)
                return false
            }
            mentionedAgents = routing.agents
        }
        // A mention does not implicitly change the room's sharing scope.
        if let outside = mentionedAgents.first(where: { target in !roster.contains { $0.id == target.id } }) {
            showToast("请先启用 @\(outside.handle) 并确认已加入本群，再发送消息。")
            return false
        }

        // Resolve the actual recipients before making any persistent changes.
        // In a review the second mention is usually the subject, not a recipient.
        let roomId = rooms[idx].id
        let proposal = todoAssignment == nil ? WatchdogService.detectWatchdogProposal(
            in: trimmed, roomId: roomId, agents: roster
        ) : nil
        let supervisorTarget = proposal.flatMap { item in roster.first { $0.id == item.targetAgentId } }
        let review = todoAssignment == nil && supervisorTarget == nil && !MessageSyntax.requestsBroadcast(trimmed)
            ? WatchdogService.detectExplicitReview(in: trimmed, mentionedAgents: mentionedAgents,
                                                   allAgents: roster, recentMessages: rooms[idx].messages) : nil
        let targets = mentionedAgents.isEmpty ? [activeOrchestrator ?? roster[0]] : mentionedAgents
        let actual = (supervisorTarget ?? review?.supervisor).map { [$0] } ?? targets
        guard checkCodexRecipients(actual, in: roomId) else { return false }

        var userMsg = ChatMessage(
            senderType: .user,
            agentId: nil,
            senderName: "我",
            content: trimmed,
            awaitingDispatch: true
        )
        if runningJobs[roomId]?.chain.userMessageID != nil || roomJobs.contains(where: {
            $0.roomId == roomId && $0.chain.userMessageID != nil
        }) {
            userMsg.supersededWhenQueued = rooms[idx].openDecisions.map(\.id)
        }
        rooms[idx].messages.append(userMsg)
        rooms[idx].updatedAt = Date()

        if let proposal {
            watchdogProposals[roomId] = proposal
            if let target = supervisorTarget {
                enqueueRoomJob(roomId, userMessageID: userMsg.id, recipients: [target],
                               proposalID: proposal.id) { [self] chain in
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
                return true
            }
        }

        // 2. Detect explicit review/audit prompt (e.g. "@gpt 审查 @neon" / "@gpt 帮我检查")
        //    Routes to the reviewing supervisor and activates the implicit Dynamic Island review pill!
        if let explicitReview = review {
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
            enqueueRoomJob(roomId, userMessageID: userMsg.id, recipients: [explicitReview.supervisor]) { [self] chain in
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
            return true
        }

        // 3. If user explicitly sent a numbered multi-step assignment with >=2 known @handles,
        //    populate the floating Todo board immediately (instead of waiting for a later orchestrator turn).
        if todoAssignment == nil {
            let existingTodos = rooms[idx].todos ?? []
            let canReplaceExisting = existingTodos.isEmpty || existingTodos.allSatisfy { $0.status == .done }
            if canReplaceExisting {
                let rosterHandles = Set(members(in: rooms[idx]).map { $0.handle.lowercased() })
                let userPlan = ControlProtocolParser.extractNaturalNumberedPlan(from: trimmed, knownHandles: rosterHandles)
                if userPlan.count >= 2 {
                    proposedPlans[roomId] = ProposedPlan(request: userMsg.id, previous: rooms[idx].todos, proposed: userPlan)
                    rooms[idx].todos = userPlan
                }
            }
        }

        enqueueRoomJob(roomId, userMessageID: userMsg.id, recipients: targets) { [self] chain in
            // Only unaddressed requests track a lead change, within the original room and roster.
            var dispatchTargets = targets
            if mentionedAgents.isEmpty, let index = rooms.firstIndex(where: { $0.id == roomId }),
               let leader = orchestrator(in: rooms[index]), leader.id != targets.first?.id,
               let original = targets.first, canDispatch(to: original.id, in: rooms[index], chain: chain),
               canDispatch(to: leader.id, in: rooms[index], chain: chain),
               let user = chain.locateUserMessage(in: rooms[index].messages) {
                dispatchTargets = [leader]
                rooms[index].messages[user].deliveries = [DeliveryReceipt(leader)]
            }
            for target in dispatchTargets {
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
        return true
    }

    public func stopCurrentRoomRuns() {
        guard let room = currentRoom else { return }
        cancelAllRuns(in: room.id)
        showToast("正在停止当前任务")
    }

    func cancelAllRuns(in roomId: UUID, includeFileJobs: Bool = false) {
        let dropped = roomJobs.filter { $0.roomId == roomId && ($0.canStop || includeFileJobs) }
        for job in dropped { withdraw(job) }
        roomJobs.removeAll { $0.roomId == roomId && ($0.canStop || includeFileJobs) }
        if !dropped.isEmpty { persistImmediatelyAsync() }
        if let job = runningJobs[roomId], job.canStop || includeFileJobs {
            job.chain.cancelled = true
        }
        for live in liveMessages.values where live.roomId == roomId { live.stopTyping(cancelled: true) }
        for handle in activeHandles.values where handle.roomId == roomId {
            handle.cancel()
        }
        watchdogChecks[roomId]?.cancel()
        updateOccupiedRooms()
    }

    // MARK: - Core Agent Execution + Explicit [[NEXT: @handle | ...]] Relay

    func canDispatch(to agentID: String, in room: TaskRoom, chain: RunChain) -> Bool {
        guard Set(room.recallSourceIDs ?? []) == chain.recallSources,
              let revision = chain.memberRevisions[agentID],
              revision == configurationRevisions[agentID, default: 0] else { return false }
        return members(in: room).contains { $0.id == agentID }
    }

    @discardableResult
    func finishUnsentJob(_ job: RoomJob) -> Bool {
        guard job.chain.userMessageID != nil,
              let index = rooms.firstIndex(where: { $0.id == job.roomId }),
              let user = job.chain.locateUserMessage(in: rooms[index].messages) else { return false }
        let request = rooms[index].messages[user]
        var changed = false
        if let plan = proposedPlans[job.roomId], plan.request == request.id {
            proposedPlans[job.roomId] = nil
            if !request.hasSuccessfulDelivery, rooms[index].todos == plan.proposed {
                rooms[index].todos = plan.previous
                changed = true
            }
        }
        if request.awaitingDispatch == true || request.deliveries?.contains(where: { $0.phase == .queued }) == true {
            rooms[index].messages[user].closeOutstandingDeliveries(reopening: false)
            changed = true
        }
        return changed
    }

    private func recordDelivery(_ phase: DeliveryReceipt.Phase, for agent: AgentConfig,
                                at index: Int, chain: RunChain) {
        guard let user = chain.locateUserMessage(in: rooms[index].messages) else { return }
        rooms[index].messages[user].updateDelivery(agent, phase)
        guard phase == .succeeded else { return }
        if rooms[index].hasAutoTitled != true,
           let title = Self.localTitle(for: rooms[index].title, input: rooms[index].messages[user].content) {
            rooms[index].title = title
            rooms[index].hasAutoTitled = true
        }
        let id = rooms[index].id
        if let plan = proposedPlans[id], plan.request == chain.userMessageID {
            proposedPlans[id] = nil
            if rooms[index].todos == plan.proposed { queueTodoMirror(plan.proposed, room: rooms[index]) }
        }
    }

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
              canModifyData, !chain.cancelled, let rIdx = rooms.firstIndex(where: { $0.id == roomId }) else { return }
        let queuedRequestIndex = chain.locateUserMessage(in: rooms[rIdx].messages)
        guard chain.userMessageID == nil || queuedRequestIndex != nil else { return }
        let refusal = "未发送给 @\(requestedAgent.handle)。成员、配置或引用范围已变更，请确认后重新发送。"
        guard canDispatch(to: requestedAgent.id, in: rooms[rIdx], chain: chain),
              let agent = agents.first(where: { $0.id == requestedAgent.id }) else {
            recordDelivery(.unsent, for: requestedAgent, at: rIdx, chain: chain)
            rooms[rIdx].messages.append(ChatMessage(senderType: .system, senderName: "发送提醒",
                                                    content: refusal, isError: true, sourceUserMessageID: chain.userMessageID))
            rooms[rIdx].updatedAt = Date()
            persistImmediatelyAsync()
            return
        }
        let configurationRevision = configurationRevisions[agent.id, default: 0]
        let effectivePermission = permissionMode.limited(to: chain.permissionCeiling)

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

        var roomSnapshot = rooms[rIdx]
        if let plan = proposedPlans[roomId], plan.request != chain.userMessageID, roomSnapshot.todos == plan.proposed {
            roomSnapshot.todos = plan.previous
        }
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
                recordDelivery(.unsent, for: agent, at: index, chain: chain)
                let detail = "未发送，无法建立本轮恢复点：\(error.localizedDescription)"
                var failure = rooms[index].messages[message]
                failure.content = detail
                failure.isStreaming = false
                failure.isError = true
                rooms[index].messages[message] = failure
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
        let allowedSources = chain.recallSources.isEmpty ? Set<UUID>() : chain.recallSources.intersection(rooms.map(\.id))
        let canonicalRoomDir = SessionBindingValidator.canonicalDirectory(roomDir)
        let existingBinding = await validatedSessionBinding(
            roomID: roomId, agent: agent, directory: canonicalRoomDir,
            configurationRevision: configurationRevision, runIdentity: runIdentity, forceNew: forceNewSession
        )
        let existingSessionId = existingBinding?.sessionId
        let globalMemory = existingSessionId == nil ? await workspace.readGlobalMemoryAsync() : ""
        let preparingAsLead = rooms.first(where: { $0.id == roomId }).flatMap { orchestrator(in: $0) }?.id == agent.id
        let recalledHistory = !allowedSources.isEmpty && (preparingAsLead || existingSessionId == nil) && !handle.isCancelled
            ? await galaxy.recallContextBlockAsync(for: instruction, currentRoomId: roomId, allowedRoomIDs: allowedSources)
            : nil
        let previousContext = deliveredContext[contextKey].flatMap { $0.sessionID == existingSessionId ? $0 : nil }
        let roomAtDispatch = rooms.first(where: { $0.id == roomId }) ?? roomSnapshot
        let currentOrchestrator = orchestrator(in: roomAtDispatch)
        let isOrchestrator = currentOrchestrator?.id == agent.id
        // File preparation may have suspended while the user reduced permissions.
        // Use one effective mode for the instruction and the immediately following dispatch.
        let dispatchMode = permissionMode.limited(to: effectivePermission)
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
            reviewPrompt: reviewPrompt,
            canWrite: writeAccess && dispatchMode != .safe
        )

        let events = PendingChatEvents()
        if !handle.isCancelled {
            setRuntime(.thinking(startedAt: handle.startedAt, latestActivity: "执行中..."), agentId: agent.id, roomId: roomId)
        }
        let streamUpdate = Task { [weak self, weak live] in
            let clock = ContinuousClock()
            var nextUpdate = clock.now
            var checkpointTimer: Task<Void, Never>?
            defer { checkpointTimer?.cancel() }
            var requestedFirstTextSave = false
            for await _ in events.notifications {
                // Present the first event immediately, coalesce bursts, then suspend fully on silence.
                if clock.now < nextUpdate { try? await clock.sleep(until: nextUpdate) }
                guard !Task.isCancelled, let live else { return }
                let batch = events.drain()
                guard !batch.isEmpty else { continue }
                live.append(batch)
                nextUpdate = clock.now.advanced(by: .milliseconds(33))
                let firstText = !requestedFirstTextSave && !batch.text.isEmpty
                // A corrected snapshot can arrive at the same rate as token deltas.
                // Save the first text and any withdrawal immediately, then at most every 2s.
                if firstText || (batch.replacesText && batch.text.isEmpty) || batch.saveRequested {
                    if firstText { requestedFirstTextSave = true }
                    checkpointTimer?.cancel()
                    checkpointTimer = nil
                    self?.persistImmediatelyAsync()
                } else if batch.hasVisibleChanges && checkpointTimer == nil {
                    // A last partial update must survive a stalled connection even if no more data arrives.
                    checkpointTimer = Task {
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        events.requestSave()
                    }
                }
            }
        }
        // Preparation above suspends MainActor for file I/O, indexing and review evidence.
        // Recheck just before dispatch, and still close any checkpoint on refusal.
        let latest = rooms.firstIndex { $0.id == roomId }
        let allowed = latest.map { canDispatch(to: agent.id, in: rooms[$0], chain: chain) } ?? false
        let interrupted = handle.isCancelled || chain.cancelled || !canModifyData
        var result: RunnerResult
        if allowed && !interrupted, let latest {
            recordDelivery(.running, for: agent, at: latest, chain: chain)
            persistImmediatelyAsync()
            chain.visitedAgentIds.insert(agent.id)
            let dispatchTitle = rooms[latest].title
            result = await runner.run(
                agent: agent, prompt: compiledPrompt, workingDirectory: canonicalRoomDir, sessionId: existingSessionId,
                readOnly: reviewState != nil, permissionMode: dispatchMode, handle: handle,
                onStreamDelta: { events.append(text: $0) },
                onActivity: { events.append(activity: $0) },
                onProgress: { events.append(progress: $0) },
                onUsageUpdate: { events.update(usage: $0) }
            )
            recordUsageEntry(roomId: roomId, roomTitle: dispatchTitle, agent: agent,
                             resolvedModelId: result.resolvedModel, usage: result.usage,
                             durationSeconds: result.durationSeconds, purpose: usagePurpose)
        } else {
            result = RunnerResult(finalText: "", sessionId: nil, activities: [],
                                  errorKind: interrupted ? .cancelled : .generic,
                                  errorMessage: interrupted ? "本次发送已停止" : refusal, durationSeconds: 0)
        }
        streamUpdate.cancel()
        events.finish()
        live.append(events.drain())
        live.stopTyping(cancelled: handle.isCancelled || result.errorKind == .cancelled)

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

        let (textWithoutTodo, proposedTodos) = ControlProtocolParser.parseTodoBlock(from: result.finalText)
        let trailingControls = ControlProtocolParser.parseTrailingControls(from: textWithoutTodo, todoItemID: todoItemID)
        let decision = trailingControls.decision
        let parsedTodos = decision == nil ? proposedTodos : nil
        let relayDirective = trailingControls.relayDirective
        let explicitlyCompleted = trailingControls.explicitlyCompleted
        let verbatim = agent.driver == .customCLI && agent.customJSONEvents != true
        let cleanText = verbatim && decision == nil && parsedTodos == nil && relayDirective == nil && !explicitlyCompleted
            ? result.finalText : trailingControls.cleanedText
        var diskTodos: [TaskTodoItem]?
        let todoFileChanged = fileChanges.contains { $0.path == "notes/TODO.md" }
        if parsedTodos == nil, result.errorKind == .none,
           todoFileChanged {
            diskTodos = await workspace.readWorkspaceTodoAsync(in: roomSnapshot)
        }

        if activeHandles[handleKey] === handle { activeHandles.removeValue(forKey: handleKey) }
        guard let finalRoomIdx = rooms.firstIndex(where: { $0.id == roomId }),
              let finalMsgIdx = rooms[finalRoomIdx].messages.firstIndex(where: { $0.id == msgId }) else { return }
        if (chain.cancelled || handle.isCancelled) && result.errorKind == .none {
            result.errorKind = .cancelled
            result.errorMessage = "已停止，内容可能不完整。"
        }
        var acceptedRelay: (directive: RelayDirective, target: AgentConfig)?
        var relayRejection: String?
        if let relayDirective, result.errorKind == .none, !chain.cancelled, !handle.isCancelled {
            if let user = chain.locateUserMessage(in: rooms[finalRoomIdx].messages),
               rooms[finalRoomIdx].messages[user].decisionReplyTo != nil {
                relayRejection = "你选择了只让 @\(agent.handle) 处理本轮任务。没有自动转交给 @\(relayDirective.targetHandle)。"
            } else if chain.hops >= chain.maxHops {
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
        // Publish the finished reply once. Mutating individual fields on @Published rooms
        // repeatedly copies the entire message buffer and exposes partial terminal states.
        var completed = rooms[finalRoomIdx].messages[finalMsgIdx]
        completed.activities = live.message.activities

        let todosBefore = rooms[finalRoomIdx].todos
        var relayedTodoItemID: UUID?
        if result.errorKind == .none, !chain.cancelled {
            let existing = rooms[finalRoomIdx].todos ?? []
            var plan = existing
            if let update = parsedTodos ?? diskTodos, update.count >= 2 || !existing.isEmpty {
                plan = TaskTodoItem.merging(update, into: existing, replacingPlan: diskTodos != nil || update.count >= 2)
            } else if decision == nil, isOrchestrator, todoItemID == nil {
                let knownHandles = Set(roomRoster.map { $0.handle.lowercased() })
                let inferred = ControlProtocolParser.extractNaturalNumberedPlan(from: cleanText, knownHandles: knownHandles)
                // Passively inferred steps can start a plan. They cannot rewrite an existing plan.
                if inferred.count >= 2, existing.isEmpty {
                    plan = inferred
                }
            }
            if let todoItemID, let item = plan.firstIndex(where: { $0.id == todoItemID }) {
                if explicitlyCompleted { plan[item].status = .done }
                else if plan[item].status == .pending && (!cleanText.isEmpty || !fileChanges.isEmpty) {
                    plan[item].status = .inProgress
                }
            }
            if let nextHandle = acceptedRelay?.target.handle.lowercased() {
                let nextSteps = plan.indices.filter {
                    plan[$0].assigneeHandle?.lowercased() == nextHandle && plan[$0].status != .done
                }
                if nextSteps.count == 1, let next = nextSteps.first {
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

        completed.isStreaming = false
        completed.durationSeconds = result.durationSeconds
        completed.fileCards = changedCards
        completed.workspaceChanges = recordedWorkspaceChanges
        if let actualModel = result.resolvedModel, !actualModel.isEmpty {
            completed.resolvedModel = actualModel
        }
        if let actualEffort = result.resolvedReasoningEffort, !actualEffort.isEmpty {
            completed.resolvedReasoningEffort = actualEffort
        }
        if let usage = result.usage, usage.hasData {
            completed.usage = usage
        }

        if result.errorKind != .none {
            let finishedAt = Date()
            let wasCancelled = chain.cancelled || handle.isCancelled || result.errorKind == .cancelled
            let retryAt = !wasCancelled && result.errorKind == .rateLimited ? finishedAt.addingTimeInterval(600) : nil
            if allowed && !wasCancelled && !result.blockedBeforeLaunch {
                recordAutomaticRelayOutcome(result.errorKind, key: contextKey, at: finishedAt, retryAt: retryAt)
            }
            if result.blockedBeforeLaunch && agent.driver == .codexCLI && !wasCancelled {
                codexBlockedTargets[roomId] = agent.id
                recheckCodex()
            }
            let dispatched = allowed && !interrupted && !result.blockedBeforeLaunch
            let phase: DeliveryReceipt.Phase = dispatched ? (wasCancelled ? .stopped : .failed) : .unsent
            recordDelivery(phase, for: agent, at: finalRoomIdx, chain: chain)
            completed.isError = true
            if wasCancelled { completed.wasStopped = true }
            // A resumed conversation can contain text beyond our last confirmed delivery.
            if dispatched && (wasCancelled || result.sessionId?.isEmpty != false || result.sessionId == existingSessionId) {
                rooms[finalRoomIdx].clearSession(for: agent.id)
                deliveredContext[contextKey] = nil
            }
            let errNote = result.errorMessage ?? (wasCancelled ? "已停止，内容可能不完整。" : "执行中断")
            let partial = result.finalText.isEmpty ? live.message.content : result.finalText
            if partial.isEmpty {
                completed.content = errNote
            } else {
                completed.content = partial + "\n\n> \(errNote)"
            }
            rooms[finalRoomIdx].messages[finalMsgIdx] = completed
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
            recordDelivery(.failed, for: agent, at: finalRoomIdx, chain: chain)
            rooms[finalRoomIdx].clearSession(for: agent.id)
            deliveredContext[contextKey] = nil
            if !chain.cancelled, !handle.isCancelled {
                recordAutomaticRelayOutcome(.generic, key: contextKey, at: Date())
            }
            let note = "本轮未收到有效回复且工作区无文件变动（可能被工具权限拦截、上下文超限或上游静默中断），建议重试或切换同事。"
            completed.isError = true
            completed.content = note
            rooms[finalRoomIdx].messages[finalMsgIdx] = completed
            rooms[finalRoomIdx].updatedAt = Date()
            setRuntime(.error(note), agentId: agent.id, roomId: roomId)
            persistImmediatelyAsync()
            return
        }

        if !chain.cancelled, !handle.isCancelled {
            recordAutomaticRelayOutcome(.none, key: contextKey, at: Date())
        }
        if configurationRevision == configurationRevisions[agent.id, default: 0], !chain.cancelled, !handle.isCancelled,
           Set(rooms[finalRoomIdx].recallSourceIDs ?? []) == chain.recallSources,
           !invalidatedSessionRuns.contains(runIdentity), rooms[finalRoomIdx].sessionBindings?[agent.id] == existingBinding,
           members(in: rooms[finalRoomIdx]).contains(where: { $0.id == agent.id }),
           let sessionID = result.sessionId,
           let binding = SessionBindingValidator.binding(sessionID: sessionID, agent: agent,
                                                        workingDirectory: canonicalRoomDir, previous: existingBinding) {
            rooms[finalRoomIdx].setSessionBinding(binding, for: agent.id)
            deliveredContext[contextKey] = PromptContextBuilder.Delivery(sessionID: sessionID, responseID: msgId, values: promptContext)
        }
        recordDelivery(.succeeded, for: agent, at: finalRoomIdx, chain: chain)
        let storedText = cleanText.isEmpty ? (relayRejection ?? "（已完成操作，未输出额外文本）") : cleanText
        completed.content = storedText
        if !chain.cancelled, !handle.isCancelled {
            completed.reviewReceipt = reviewEvidence?.receipt
        }
        completed.relayTarget = acceptedRelay?.target.handle
        completed.decision = decision
        rooms[finalRoomIdx].messages[finalMsgIdx] = completed
        if let relayRejection, !cleanText.isEmpty {
            rooms[finalRoomIdx].messages.append(ChatMessage(
                senderType: .system, agentId: nil, senderName: "接力保护", content: relayRejection
            ))
        }
        rooms[finalRoomIdx].updatedAt = Date()
        setRuntime(.idle, agentId: agent.id, roomId: roomId)
        persistImmediatelyAsync()
        refreshGalaxyIndexInBackground(roomId: roomId)

        if let acceptedRelay, !chain.cancelled, !handle.isCancelled {
            let (relay, nextAgent) = acceptedRelay
            chain.hops += 1

            // Keep the review banner and the user's selected write policy for mixed editing requests.
            let relayLower = relay.instruction.lowercased()
            let hasReviewVerb = ["审核", "审查", "审阅", "复核", "审计", "检查", "验收", "review", "audit"].contains(where: { relayLower.contains($0) })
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

    // Extract one short line locally. Never send a second request for naming.
    private static func localTitle(for current: String, input: String) -> String? {
        let greetings: Set<String> = ["你好", "您好", "哈喽", "嗨", "在吗", "在不在", "测试",
                                      "test", "hi", "hello", "hey", "ok", "好的", "嗯", "收到"]
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        guard current.isEmpty || ["新任务", "欢迎工作台"].contains(current)
                || greetings.contains(current.trimmingCharacters(in: trim).lowercased()) else { return nil }
        for line in input.split(whereSeparator: \.isNewline) {
            let text = String(line)
                .replacingOccurrences(of: #"^(?:@[\w-]+(?:[\s,，、]+|$))+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = text.trimmingCharacters(in: trim).lowercased()
            if !normalized.isEmpty && !greetings.contains(normalized) { return String(text.prefix(16)) }
        }
        return nil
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
