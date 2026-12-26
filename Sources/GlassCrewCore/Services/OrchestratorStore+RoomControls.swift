import Foundation

extension TaskRoom {
    public static func validatedTitle(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 1024, value.count <= 80,
              value.unicodeScalars.contains(where: { !$0.properties.isWhitespace && $0.properties.generalCategory != .format }),
              !value.unicodeScalars.contains(where: {
                  [.lineSeparator, .paragraphSeparator, .control].contains($0.properties.generalCategory)
              }) else { return nil }
        return value
    }
}

/// Only operations whose results the user could lose are included. Routine
/// roster mirrors and search indexing never cause an exit confirmation.
public struct QuitWorkSummary: Equatable, Sendable {
    public var running: Int
    public var queued: Int
    public var imports: Int
    public var undos: Int
    public var isEmpty: Bool { running == 0 && queued == 0 && imports == 0 && undos == 0 }
}

extension OrchestratorStore {
    public var workAtQuit: QuitWorkSummary {
        QuitWorkSummary(running: runningJobs.values.filter(\.canStop).count + watchdogChecks.count,
                        queued: roomJobs.filter(\.canStop).count, imports: attachmentBatches.count,
                        undos: undoStates.count)
    }

    /// Rename the display label. File paths, active CLI sessions and recall
    /// authorizations stay tied to the same immutable room and folder IDs.
    @discardableResult
    public func renameRoom(_ id: UUID, from original: String, to newTitle: String) -> Bool {
        guard canModifyData, let index = rooms.firstIndex(where: { $0.id == id }),
              rooms[index].title.utf8.elementsEqual(original.utf8),
              let title = TaskRoom.validatedTitle(newTitle) else { return false }
        var room = rooms[index]
        room.title = title
        room.hasAutoTitled = true
        room.updatedAt = Date()
        rooms[index] = room
        persistImmediatelyAsync()
        if galaxySnapshot.indexedAt != .distantPast { refreshGalaxyIndexInBackground(roomId: id) }
        return true
    }
}
