import Dispatch

/// Actor jobs, synchronous file access and fire-and-forget writes must enter the
/// same serial queue, including when a task resumes after an await. Use ordinary
/// Dispatch submissions for all three so their ordering is visible to TSan.
final class WorkspaceSerialExecutor: SerialExecutor {
    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { [self] in
            job.runSynchronously(on: asUnownedSerialExecutor())
        }
    }

    func checkIsolated() {
        dispatchPrecondition(condition: .onQueue(queue))
    }

    func async(_ body: @escaping @Sendable () -> Void) {
        queue.async(execute: body)
    }

    func sync<T: Sendable>(_ body: @Sendable () -> T) -> T {
        dispatchPrecondition(condition: .notOnQueue(queue))
        return queue.sync(execute: body)
    }
}
