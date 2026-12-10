import Foundation

extension OrchestratorStore {
    public func refreshCanUndoForCurrentRoom() {
        undoCheckTask?.cancel()
        guard let room = currentRoom else {
            checkpointPreview = nil
            isLoadingCheckpointPreview = false
            return
        }
        isLoadingCheckpointPreview = true
        let targetRoomId = room.id
        undoCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let files = try? await self.workspace.previewLastRoundUndoAsync(in: room)
            guard !Task.isCancelled, self.currentRoom?.id == targetRoomId else { return }
            self.checkpointPreview = files.map { CheckpointPreview(roomID: targetRoomId, files: $0) }
            self.isLoadingCheckpointPreview = false
        }
    }

    public func undoAttributionName(for preview: CheckpointPreview) -> String? {
        guard let room = currentRoom, room.id == preview.roomID,
              let turn = checkpointTurn(preview.files, in: room) else { return nil }
        return room.messages.last(where: { $0.id == turn.replyID && $0.senderType == .agent && !$0.isStreaming })?.senderName
    }

    func checkpointTurn(_ preview: WorkspaceHistory.UndoPreview, in room: TaskRoom) -> CheckpointChatTurn? {
        preview.roundID.flatMap { room.checkpointTurns?[$0] }
    }

    // MARK: - File Drag & Drop + Async Undo Snapshot

    public func attachFiles(_ urls: [URL], roomId: UUID? = nil) {
        guard canModifyData, !urls.isEmpty else { return }
        let target = roomId ?? currentRoom?.id
        guard let room = rooms.first(where: { $0.id == target }) else { return }
        let roomId = room.id
        let agentsSnapshot = agents

        enqueueRoomJob(room.id, canStop: false) { [self] _ in
            _ = await workspace.ensureRoomReady(for: room, agents: agentsSnapshot)
            var cards: [FileCardItem] = []
            for url in urls {
                if let card = await workspace.copyAttachmentAsync(url, into: room) {
                    cards.append(card)
                }
            }
            guard !cards.isEmpty else { return }

            await MainActor.run {
                guard let idx = self.rooms.firstIndex(where: { $0.id == roomId }) else { return }
                let names = cards.map(\.fileName).joined(separator: "、")
                let msg = ChatMessage(
                    senderType: .system,
                    agentId: nil,
                    senderName: "共享文件",
                    content: "已放入当前任务共享区：\(names)",
                    fileCards: cards
                )
                self.rooms[idx].messages.append(msg)
                self.rooms[idx].updatedAt = Date()
                self.persistImmediatelyAsync()
                self.refreshGalaxyIndexInBackground(roomId: roomId)
            }

            _ = await workspace.createSilentSnapshotAsync(in: room, label: "attach files")
            await MainActor.run {
                self.refreshCanUndoForCurrentRoom()
            }
        }
    }

    public func undoLastRoundInCurrentRoom(preview: CheckpointPreview? = nil, includeChatTurn: Bool = false) {
        guard canModifyData, let room = currentRoom, undoStates.isEmpty,
              let preview = preview ?? currentCheckpointPreview, preview.roomID == room.id else { return }
        if includeChatTurn, undoAttributionName(for: preview) == nil {
            showToast("这个检查点只能恢复文件。")
            return
        }
        undoStates[room.id] = .queued
        showToast(includeChatTurn ? "正在回退文件与本轮对话…" : "正在撤回上一轮文件改动…")

        enqueueRoomJob(room.id, canStop: false) { [self] _ in
            guard undoStates[room.id] == .queued else { return }
            undoStates[room.id] = .applying
            defer {
                undoStates.removeValue(forKey: room.id)
                refreshCanUndoForCurrentRoom()
            }

            do {
                let current = rooms.first(where: { $0.id == room.id })
                guard let current else { return }
                let turn = checkpointTurn(preview.files, in: current)
                if includeChatTurn {
                    guard let turn, current.messages.contains(where: {
                        $0.id == turn.replyID && $0.senderType == .agent && !$0.isStreaming
                    }) else { throw WorkspaceHistory.Failure.stalePreview }
                }
                let undo = try await workspace.applyCheckpointUndo(in: current, expectedAfter: preview.files.after)
                let changes = undo.preview.changes
                let todoFileChanged = changes.contains { $0.path == "notes/TODO.md" }
                let diskTodos = todoFileChanged ? await workspace.readWorkspaceTodoAsync(in: current) : nil
                guard let idx = rooms.firstIndex(where: { $0.id == room.id }) else {
                    throw WorkspaceHistory.Failure.pendingRecovery
                }
                let original = rooms[idx]
                let actor = includeChatTurn ? turn.flatMap { entry in
                    original.messages.first(where: { $0.id == entry.replyID })?.senderName
                } : nil
                let summaryText = Self.formatUndoSummary(changes)
                let notice = actor.map { "已回退检查点（撤回 \($0) 的本轮对话与文件改动）：\(summaryText)" }
                    ?? "已撤回上一轮文件改动：\(summaryText)"
                let message = ChatMessage(senderType: .system, agentId: nil, senderName: "检查点回退", content: notice)
                let briefFileChanged = changes.contains { $0.path == "notes/BRIEF.md" }

                func applyingState(to room: TaskRoom) -> TaskRoom {
                    var updated = room
                    if briefFileChanged { Self.clearCheckpointCompression(in: &updated) }
                    if todoFileChanged {
                        let preservedIDs = room.todos == turn?.todosAfter ? turn?.todosBefore : room.todos
                        updated.todos = diskTodos.map { TaskTodoItem.merging($0, into: preservedIDs ?? [], replacingPlan: true) }
                    } else if includeChatTurn, let turn, room.todos == turn.todosAfter {
                        updated.todos = turn.todosBefore
                    }
                    if includeChatTurn, let turn,
                       let replyIndex = updated.messages.firstIndex(where: { $0.id == turn.replyID }) {
                        // Providers can mutate saved sessions in place; old IDs cannot restore their content.
                        for message in updated.messages[replyIndex...] {
                            if let id = message.agentId { updated.agentSessions.removeValue(forKey: id) }
                        }
                        let removeUser = turn.userMessageID.flatMap { id in
                            updated.messages.contains { $0.id != turn.replyID && $0.sourceUserMessageID == id } ? nil : id
                        }
                        let userIndex = removeUser.flatMap { id in updated.messages.firstIndex { $0.id == id } }
                        if min(replyIndex, userIndex ?? replyIndex) < (updated.compressedUpToCount ?? 0) {
                            Self.clearCheckpointCompression(in: &updated)
                        }
                        updated.messages.removeAll { $0.id == turn.replyID || $0.id == removeUser }
                    } else if let turn, let replyIndex = updated.messages.firstIndex(where: { $0.id == turn.replyID }) {
                        // Retain the conversation, but its reverted files are no longer evidence for the next review.
                        updated.messages[replyIndex].workspaceChanges = []
                    }
                    if let roundID = undo.preview.roundID { updated.checkpointTurns?.removeValue(forKey: roundID) }
                    updated.messages.append(message)
                    updated.updatedAt = message.timestamp
                    updated.lastAppliedUndo = undo.preview.after
                    return updated
                }

                isSavingCheckpoint = true
                persistDebounceTask?.cancel()
                defer {
                    isSavingCheckpoint = false
                    persistImmediatelyAsync()
                }
                // Publish the SQLite receipt before changing live state. Regular saves are paused
                // until the receipt result is known, so a failed receipt cannot leak into a later save.
                var persisted = makePersistedSnapshot()
                persisted.rooms[idx] = applyingState(to: original)
                do {
                    try await workspace.saveUndoState(persisted)
                } catch let storageFailure {
                    do { try await workspace.compensateCheckpointUndo(undo, in: current) }
                    catch { throw WorkspaceHistory.Failure.pendingRecovery }
                    throw storageFailure
                }
                let currentIdx = rooms.firstIndex(where: { $0.id == room.id })
                if let currentIdx {
                    let previousTodos = rooms[currentIdx].todos
                    rooms[currentIdx] = applyingState(to: rooms[currentIdx])
                    clearWorkspaceDedupCache(forRoomId: room.id)
                    if !todoFileChanged, previousTodos != rooms[currentIdx].todos {
                        queueTodoMirror(rooms[currentIdx].todos, room: rooms[currentIdx])
                    }
                }
                try await workspace.finalizeCheckpointUndo(undo, in: current)
                let roomDir = workspace.roomDirectory(for: current)
                let invalidatedPaths = Set(changes.map { roomDir.appendingPathComponent($0.path).path })
                refreshGalaxyIndexInBackground(roomId: room.id, invalidating: invalidatedPaths)
                showToast(notice)
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    nonisolated private static func clearCheckpointCompression(in room: inout TaskRoom) {
        room.compressedUpToCount = nil
        room.verifiedCompressionThrough = nil
        room.verifiedCompressionBrief = nil
        room.agentSessions.removeAll()
    }

    private static func formatUndoSummary(_ changes: [WorkspaceHistory.Change]) -> String {
        let visible = changes.filter {
            !$0.path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) &&
                !["AGENTS.md", "CLAUDE.md", "GEMINI.md"].contains($0.path)
        }
        let target = visible.isEmpty ? changes : visible
        let parts = target.prefix(4).map { change -> String in
            let name = (change.path as NSString).lastPathComponent
            switch change.kind {
            case .added: return "已删除 \(name)"
            case .modified: return "已恢复 \(name)"
            case .deleted: return "已找回 \(name)"
            }
        }
        let joined = parts.joined(separator: "、")
        if target.count > 4 {
            return "\(joined) 等 \(target.count) 个文件"
        }
        return joined.isEmpty ? "工作区文件已还原" : joined
    }
}
