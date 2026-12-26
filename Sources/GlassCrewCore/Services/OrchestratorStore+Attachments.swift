import Foundation

/// Reserve a batch at drop time, before the item providers finish. The token
/// binds late callbacks to the original room and can be completed only once.
public struct AttachmentBatch: Equatable, Sendable {
    let id = UUID()
    let roomID: UUID
    let count: Int
    var reading = true
}

extension OrchestratorStore {
    @discardableResult
    public func beginAttachmentBatch(in roomID: UUID, count: Int) -> AttachmentBatch? {
        guard canModifyData, count > 0, rooms.contains(where: { $0.id == roomID }) else { return nil }
        let batch = AttachmentBatch(roomID: roomID, count: count)
        attachmentBatches[batch.id] = batch
        return batch
    }

    public func attachFiles(_ urls: [URL], roomId: UUID? = nil) {
        guard let id = roomId ?? selectedRoomId,
              let batch = beginAttachmentBatch(in: id, count: urls.count) else { return }
        resolveAttachments(urls, for: batch)
    }

    /// Missing provider results are part of the failure count. Successful
    /// items keep their original order and get individual file cards.
    public func resolveAttachments(_ urls: [URL], for batch: AttachmentBatch) {
        guard attachmentBatches[batch.id] == batch else { return }
        guard canModifyData, let room = rooms.first(where: { $0.id == batch.roomID }),
              urls.count <= batch.count else {
            attachmentBatches[batch.id] = nil
            if selectedRoomId == batch.roomID { showToast("当前无法导入附件，请稍后再试。") }
            return
        }
        attachmentBatches[batch.id]?.reading = false
        enqueueImport(urls, into: room, batch: batch)
    }

    public func hasPendingAttachments(in roomID: UUID) -> Bool {
        attachmentBatches.values.contains { $0.roomID == roomID }
    }

    public func inputHoldReason(in roomID: UUID) -> String? {
        if undoStates[roomID] != nil { return "文件回退中，完成后可发送" }
        let count = attachmentBatches.values.reduce(0) { $0 + ($1.roomID == roomID ? $1.count : 0) }
        guard count > 0 else { return nil }
        if workStatus(in: roomID).isActive {
            return "等待导入 \(count) 个附件，完成后可发送"
        }
        return "正在导入 \(count) 个附件，完成后可发送"
    }

    private func enqueueImport(_ urls: [URL], into room: TaskRoom, batch: AttachmentBatch) {
        let roomId = room.id
        let agentsSnapshot = members(in: room)

        enqueueRoomJob(room.id, canStop: false) { [self] chain in
            defer { attachmentBatches[batch.id] = nil }
            _ = await workspace.ensureRoomReady(for: room, agents: agentsSnapshot)
            var cards: [FileCardItem] = []
            var failed: [String] = []
            for url in urls {
                guard !chain.cancelled else { return }
                if let card = await workspace.copyAttachmentAsync(url, into: room) {
                    cards.append(card)
                } else {
                    failed.append(url.lastPathComponent)
                }
            }
            guard rooms.contains(where: { $0.id == roomId }) else { return }
            let unresolved = batch.count - urls.count
            let failedCount = failed.count + unresolved
            if failedCount > 0 {
                if unresolved > 0 { failed.append("\(unresolved) 个拖放项目无法读取或已超时") }
                let info = "附件导入成功 \(cards.count) 个，失败 \(failedCount) 个。请选取可读的普通文件，文件夹和链接不会导入。"
                if let idx = rooms.firstIndex(where: { $0.id == roomId }) {
                    rooms[idx].messages.append(ChatMessage(senderType: .system, senderName: "附件导入",
                                                            content: info + "\n" + failed.joined(separator: "、"), isError: true))
                    rooms[idx].updatedAt = Date()
                    persistImmediatelyAsync()
                }
                if currentRoom?.id == roomId { showToast(info) }
            }
            guard !cards.isEmpty else { return }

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

            let saved = await workspace.createSilentSnapshotAsync(in: room, label: "attach files")
            if !saved, let idx = rooms.firstIndex(where: { $0.id == roomId }) {
                let warning = "附件已复制，但未能建立恢复点。请保留原文件。"
                rooms[idx].messages.append(ChatMessage(senderType: .system, senderName: "附件导入",
                                                       content: warning, isError: true))
                rooms[idx].updatedAt = Date()
                persistImmediatelyAsync()
                if currentRoom?.id == roomId { showToast(warning) }
            }
            if currentRoom?.id == roomId { refreshCanUndoForCurrentRoom() }
        }
    }
}
