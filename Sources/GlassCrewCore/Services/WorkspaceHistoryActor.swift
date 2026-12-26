import Darwin
import Dispatch
import Foundation

/// One process-wide coordinator. A blocking Git subprocess occupies one worker,
/// never the scheduling queue, the file coordinator, or the persistence queue.
actor WorkspaceHistoryActor {
    static let shared = WorkspaceHistoryActor()
    private let executor = WorkspaceSerialExecutor(label: "app.glasscrew.workspace.history")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    private actor Worker {
        private let executor: WorkspaceSerialExecutor
        nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

        init(_ index: Int) {
            executor = WorkspaceSerialExecutor(label: "app.glasscrew.workspace.git.\(index)")
        }

        func run<T: Sendable>(at directory: URL,
                              _ operation: @Sendable (WorkspaceHistory) throws -> T) rethrows -> T {
            try operation(WorkspaceHistory(directory: directory))
        }
    }

    // Use the directory identity even before Git init, when .git does not exist.
    // Linked worktrees can share refs outside either room. If metadata is indirect
    // or unavailable, run alone rather than assuming the two repositories differ.
    private enum Scope: Equatable {
        case room(dev_t, ino_t)
        case exclusive

        static func resolve(_ directory: URL) -> Scope {
            var info = stat()
            guard stat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return .exclusive }
            let room = Scope.room(info.st_dev, info.st_ino)
            let meta = directory.appendingPathComponent(".git")
            guard lstat(meta.path, &info) == 0 else { return errno == ENOENT ? room : .exclusive }
            guard info.st_mode & S_IFMT == S_IFDIR else { return .exclusive }
            guard lstat(meta.appendingPathComponent("commondir").path, &info) != 0, errno == ENOENT else {
                return .exclusive
            }
            return room
        }
    }

    private struct Waiting {
        let directory: URL
        let continuation: CheckedContinuation<Worker, Never>
    }

    private var available = [Worker(0), Worker(1)]
    private var active: [ObjectIdentifier: Scope] = [:]
    private var waiting: [Waiting] = []

    private func grantWaitingWork() {
        var index = 0
        while !available.isEmpty && index < waiting.count {
            if active.values.contains(.exclusive) { return }
            let scope = Scope.resolve(waiting[index].directory)
            // Never bypass a waiting exclusive job. Unrelated rooms can pass a
            // busy room, but requests for the same room stay in admission order.
            if scope == .exclusive && !active.isEmpty { return }
            if active.values.contains(scope) {
                index += 1
                continue
            }
            let worker = available.removeLast()
            active[ObjectIdentifier(worker)] = scope
            waiting.remove(at: index).continuation.resume(returning: worker)
        }
    }

    func perform<T: Sendable>(
        at directory: URL,
        _ operation: @Sendable (WorkspaceHistory) throws -> T
    ) async rethrows -> T {
        let worker = await withCheckedContinuation { continuation in
            waiting.append(Waiting(directory: directory, continuation: continuation))
            grantWaitingWork()
        }
        defer {
            active[ObjectIdentifier(worker)] = nil
            available.append(worker)
            grantWaitingWork()
        }
        return try await worker.run(at: directory, operation)
    }

    func recoverUndoTransactions(_ rooms: [TaskRoom], under tasksRootURL: URL) async -> [String] {
        var errors: [String] = []
        for room in rooms {
            let directory = tasksRootURL.appendingPathComponent(room.folderName, isDirectory: true)
            do {
                try await perform(at: directory) { history in
                    if history.mayNeedUndoRecovery {
                        try history.recoverUndo(persistedAfter: room.lastAppliedUndo)
                    }
                }
            } catch {
                errors.append("\(room.title) 的检查点回退等待恢复。\(error.localizedDescription)")
            }
        }
        return errors
    }
}
