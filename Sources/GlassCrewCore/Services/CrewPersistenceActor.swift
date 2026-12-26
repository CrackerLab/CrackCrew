import Dispatch
import Foundation
import Darwin

/// Owns the profile lock, SQLite connection and queued database writes.
actor CrewPersistenceActor {
    private let executor = WorkspaceSerialExecutor(label: "app.glasscrew.workspace.persistence")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    private let rootURL: URL
    private var repository: CrewRepository?
    private var profileLock: ProfileLock?
    private var usageAvailable = false
    private var pendingState: PersistedAppState?
    private var pendingUsage: [UsageWrite] = []
    private var stateSaveError: String?
    private var usageSaveError: String?

    init(rootURL: URL) {
        self.rootURL = rootURL
    }

    private enum UsageWrite {
        case replace([UsageLedgerEntry])
        case append(UsageLedgerEntry)
    }

    private final class ProfileLock {
        let fd: Int32

        init(root: URL) throws {
            let path = root.appendingPathComponent(".crew-storage.lock").path
            let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw LocalSQLite.Failure(message: "无法锁定本地任务目录。") }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                Darwin.close(fd)
                throw LocalSQLite.Failure(message: "已有 CrackCrew 实例在写入此任务目录。关闭其他实例后重新打开即可恢复写入。")
            }
            self.fd = fd
        }

        deinit { Darwin.close(fd) }
    }

    func loadStartupData() -> WorkspaceManager.StartupData {
        usageAvailable = false
        var data = WorkspaceManager.StartupData()
        do {
            if profileLock == nil {
                do {
                    profileLock = try ProfileLock(root: rootURL)
                } catch {
                    data.readOnlyReason = error.localizedDescription
                }
            }
            let repository = try CrewRepository(root: rootURL, readOnly: profileLock == nil)
            self.repository = repository
            do {
                data.state = try repository.loadState()
                if let issue = repository.stateRecoveryMessage { data.readOnlyReason = issue }
            } catch {
                data.readOnlyReason = "聊天记录：\(error.localizedDescription)"
            }
            do {
                data.usage = try repository.loadUsage()
                usageAvailable = data.readOnlyReason == nil
            } catch { data.errors.append("用量：\(error.localizedDescription)") }
        } catch {
            data.readOnlyReason = data.readOnlyReason ?? error.localizedDescription
        }
        return data
    }

    // Enqueue before returning, so an immediately following flush sees these writes.
    nonisolated func scheduleStateSave(_ state: PersistedAppState) {
        executor.async {
            self.assumeIsolated {
                $0.pendingState = state
                $0.commitPendingWrites()
            }
        }
    }

    nonisolated func scheduleUsageSave(_ entries: [UsageLedgerEntry]) {
        executor.async {
            self.assumeIsolated {
                guard $0.usageAvailable else { return }
                $0.pendingUsage = [.replace(entries)]
                $0.commitPendingWrites()
            }
        }
    }

    nonisolated func scheduleUsageAppend(_ entry: UsageLedgerEntry) {
        executor.async {
            self.assumeIsolated {
                guard $0.usageAvailable else { return }
                $0.pendingUsage.append(.append(entry))
                $0.commitPendingWrites()
            }
        }
    }

    private func commitPendingWrites() {
        executor.checkIsolated()
        guard let repository, profileLock != nil else { return }
        let oldStateError = stateSaveError
        let oldUsageError = usageSaveError
        if let state = pendingState {
            do {
                try repository.saveState(state)
                pendingState = nil
                stateSaveError = nil
            } catch {
                stateSaveError = "聊天记录未保存：\(error.localizedDescription)"
            }
        }
        var committed = 0
        for write in pendingUsage {
            do {
                switch write {
                case .append(let entry): try repository.appendUsage(entry)
                case .replace(let ledger): try repository.saveUsage(ledger)
                }
                committed += 1
                usageSaveError = nil
            } catch {
                usageSaveError = "用量记录未保存：\(error.localizedDescription)"
                break
            }
        }
        if committed > 0 { pendingUsage.removeFirst(committed) }
        if oldStateError != stateSaveError || oldUsageError != usageSaveError {
            let notice = WorkspaceManager.StorageNotice(stateError: stateSaveError, usageError: usageSaveError)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: WorkspaceManager.storageFailure, object: notice)
            }
        }
    }

    func flushPersistence() -> [String] {
        commitPendingWrites()
        return [stateSaveError, usageSaveError].compactMap { $0 }
    }

    func flushChatBeforeRunning() -> Bool {
        commitPendingWrites()
        return profileLock != nil && stateSaveError == nil
    }

    func saveUndoState(_ state: PersistedAppState) throws {
        guard let repository, profileLock != nil else { throw LocalSQLite.Failure(message: "存储不可用") }
        try repository.saveState(state)
        pendingState = nil
    }

    func credentialPreview() throws -> CredentialPreview {
        guard let repository else { throw LocalSQLite.Failure(message: "尚未打开存储。") }
        return try repository.credentialPreview()
    }

    func updateLegacyCredentials(_ preview: CredentialPreview, restore: Bool) throws {
        guard let repository, profileLock != nil, stateSaveError == nil, pendingState == nil else {
            throw LocalSQLite.Failure(message: "当前配置尚未完成保存，无法继续。")
        }
        try repository.updateLegacyCredentials(preview, restore: restore)
    }
}
