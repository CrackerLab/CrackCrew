import Foundation

/// A per-room snapshot. The identifiers distinguish the job a person saw from
/// a later job that may have started while its stop menu was open.
public struct RoomWorkStatus: Equatable, Sendable {
    public internal(set) var runningID: UUID?
    public internal(set) var isStopping = false
    public internal(set) var waiting: [UUID] = []
    var otherJobs: [UUID] = []
    var checking = false

    public var isActive: Bool {
        runningID != nil || !waiting.isEmpty || !otherJobs.isEmpty || checking
    }
}

extension ChatMessage {
    /// Return text only. Never synthesize the original authorization or a handoff.
    public var mayRecoverText: Bool {
        guard senderType == .user, !content.isEmpty, isError, !isStreaming,
              decisionReplyTo == nil, awaitingDispatch != true,
              let deliveries, !deliveries.isEmpty else { return false }
        return deliveries.allSatisfy { !$0.phase.pending && $0.phase != .succeeded }
    }
}

extension OrchestratorStore {
    public func workStatus(in roomID: UUID) -> RoomWorkStatus {
        workByRoom[roomID] ?? RoomWorkStatus()
    }

    /// Only evaluated while the user is inspecting the queue. Looking up by the
    /// recorded index is constant time in the ordinary append-only case.
    public func queuedRequests(in roomID: UUID) -> [ChatMessage] {
        guard currentRoom?.id == roomID, let room = currentRoom else { return [] }
        return roomJobs.compactMap { job in
            guard job.roomId == roomID, job.canStop,
                  let i = job.chain.locateUserMessage(in: room.messages) else { return nil }
            return room.messages[i]
        }
    }

    @discardableResult
    public func withdrawQueuedRequest(roomID: UUID, messageID: UUID) -> Bool {
        guard canModifyData, selectedRoomId == roomID, let index = currentRoomIndex,
              let pending = roomJobs.firstIndex(where: {
                  $0.roomId == roomID && $0.canStop && $0.chain.userMessageID == messageID
              }),
              let at = roomJobs[pending].chain.locateUserMessage(in: rooms[index].messages)
        else { return false }
        let request = rooms[index].messages[at]
        guard request.senderType == .user, request.awaitingDispatch == true,
              let receipts = request.deliveries, !receipts.isEmpty,
              receipts.allSatisfy({ $0.phase == .queued }) else { return false }
        let job = roomJobs.remove(at: pending)
        withdraw(job)
        updateOccupiedRooms()
        persistImmediatelyAsync()
        return true
    }

    func withdraw(_ job: RoomJob) {
        job.chain.cancelled = true
        if let proposal = job.proposalID, watchdogProposals[job.roomId]?.id == proposal {
            watchdogProposals.removeValue(forKey: job.roomId)
        }
        finishUnsentJob(job)
    }

    public func recoverableText(roomID: UUID, messageID: UUID) -> String? {
        guard canModifyData, currentRoom?.id == roomID,
              let request = currentRoom?.messages.last(where: { $0.id == messageID }),
              request.mayRecoverText else { return nil }
        return request.content
    }

    /// Stop this request (including its remaining recipients and relays). The
    /// following requests retain their order, permission caps and original roster.
    @discardableResult
    public func stopTurn(roomID: UUID, runningID: UUID) -> Bool {
        guard selectedRoomId == roomID, let job = runningJobs[roomID],
              job.id == runningID, job.canStop, !job.chain.cancelled else { return false }
        job.chain.cancelled = true
        for live in liveMessages.values where live.roomId == roomID { live.stopTyping(cancelled: true) }
        for handle in activeHandles.values where handle.roomId == roomID { handle.cancel() }
        updateOccupiedRooms()
        return true
    }

    @discardableResult
    public func stopRoomWork(roomID: UUID, expected: RoomWorkStatus) -> Bool {
        guard selectedRoomId == roomID, workStatus(in: roomID) == expected,
              isRoomBusy(roomID) else { return false }
        stopCurrentRoomRuns()
        return true
    }
}
