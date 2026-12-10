import Dispatch
import Foundation

/// Runs Git commands independently of room metadata, attachment and chat operations.
actor WorkspaceHistoryActor {
    private let executor = DispatchSerialQueue(label: "app.glasscrew.workspace.git", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    func perform<T: Sendable>(
        at directory: URL,
        _ operation: @Sendable (WorkspaceHistory) throws -> T
    ) rethrows -> T {
        try operation(WorkspaceHistory(directory: directory))
    }

    func recoverUndoTransactions(_ rooms: [TaskRoom], under tasksRootURL: URL) -> [String] {
        rooms.compactMap { room in
            let directory = tasksRootURL.appendingPathComponent(room.folderName, isDirectory: true)
            let history = WorkspaceHistory(directory: directory)
            guard history.mayNeedUndoRecovery else { return nil }
            do {
                try history.recoverUndo(persistedAfter: room.lastAppliedUndo)
                return nil
            } catch {
                return "\(room.title) 的检查点回退等待恢复。\(error.localizedDescription)"
            }
        }
    }
}
