namespace CrackCrew.Core;

/// <summary>
/// Owns the profile lock, SQLite connection and queued database writes. The queued saves commit on
/// the actor in submission order; a failing write is reported through the storage-failure notice and
/// retried with the next flush.
/// </summary>
public sealed class CrewPersistenceActor : AsyncActor
{
    private readonly string _rootURL;
    private CrewRepository? _repository;
    private ProfileLock? _profileLock;
    private bool _usageAvailable;
    private PersistedAppState? _pendingState;
    private readonly List<UsageWrite> _pendingUsage = [];
    private string? _stateSaveError;
    private string? _usageSaveError;

    public CrewPersistenceActor(string rootURL)
    {
        _rootURL = rootURL;
    }

    private abstract record UsageWrite;

    private sealed record ReplaceLedger(IReadOnlyList<UsageLedgerEntry> Entries) : UsageWrite;

    private sealed record AppendEntry(UsageLedgerEntry Entry) : UsageWrite;

    /// <summary>
    /// The cross-instance writer lock. WIN: `flock(LOCK_EX|LOCK_NB)` on a freshly created file
    /// descriptor becomes a <see cref="FileStream"/> opened with <see cref="FileShare.None"/>, held
    /// open for the lock's lifetime — the second opener fails with a sharing violation.
    /// </summary>
    private sealed class ProfileLock : IDisposable
    {
        private const int ErrorSharingViolation = unchecked((int)0x80070020);

        private readonly FileStream _stream;

        public ProfileLock(string root)
        {
            var path = Paths.Append(root, ".crew-storage.lock");
            FileStream stream;
            try
            {
                stream = new FileStream(path, FileMode.OpenOrCreate, FileAccess.Write, FileShare.None);
            }
            catch (Exception error)
            {
                throw new LocalSQLiteException(error is IOException && error.HResult == ErrorSharingViolation
                    ? "已有 CrackCrew 实例在写入此任务目录。关闭其他实例后重新打开即可恢复写入。"
                    : "无法锁定本地任务目录。");
            }
            _stream = stream;
        }

        public void Dispose() => _stream.Dispose();
    }

    public Task<WorkspaceManager.StartupData> LoadStartupData() => Exclusive(() =>
    {
        _usageAvailable = false;
        var data = new WorkspaceManager.StartupData();
        try
        {
            if (_profileLock is null)
            {
                try
                {
                    _profileLock = new ProfileLock(_rootURL);
                }
                catch (Exception error)
                {
                    data.ReadOnlyReason = error.Message;
                }
            }
            var repository = new CrewRepository(_rootURL, readOnly: _profileLock is null);
            _repository = repository;
            try
            {
                data.State = repository.LoadState();
                if (repository.StateRecoveryMessage is { } issue) data.ReadOnlyReason = issue;
            }
            catch (Exception error)
            {
                data.ReadOnlyReason = "聊天记录：" + error.Message;
            }
            try
            {
                data.Usage = repository.LoadUsage();
                _usageAvailable = data.ReadOnlyReason is null;
            }
            catch (Exception error)
            {
                data.Errors.Add("用量：" + error.Message);
            }
        }
        catch (Exception error)
        {
            data.ReadOnlyReason ??= error.Message;
        }
        return Task.FromResult(data);
    });

    // Enqueue before returning, so an immediately following flush sees these writes.
    public void ScheduleStateSave(PersistedAppState state)
    {
        Enqueue(() =>
        {
            _pendingState = state;
            CommitPendingWrites();
            return Task.CompletedTask;
        });
    }

    public void ScheduleUsageSave(IReadOnlyList<UsageLedgerEntry> entries)
    {
        Enqueue(() =>
        {
            if (!_usageAvailable) return Task.CompletedTask;
            _pendingUsage.Clear();
            _pendingUsage.Add(new ReplaceLedger(entries));
            CommitPendingWrites();
            return Task.CompletedTask;
        });
    }

    public void ScheduleUsageAppend(UsageLedgerEntry entry)
    {
        Enqueue(() =>
        {
            if (!_usageAvailable) return Task.CompletedTask;
            _pendingUsage.Add(new AppendEntry(entry));
            CommitPendingWrites();
            return Task.CompletedTask;
        });
    }

    private void CommitPendingWrites()
    {
        if (_repository is null || _profileLock is null) return;
        var oldStateError = _stateSaveError;
        var oldUsageError = _usageSaveError;
        if (_pendingState is { } state)
        {
            try
            {
                _repository.SaveState(state);
                _pendingState = null;
                _stateSaveError = null;
            }
            catch (Exception error)
            {
                _stateSaveError = "聊天记录未保存：" + error.Message;
            }
        }
        var committed = 0;
        foreach (var write in _pendingUsage)
        {
            try
            {
                switch (write)
                {
                    case AppendEntry append:
                        _repository.AppendUsage(append.Entry);
                        break;
                    case ReplaceLedger ledger:
                        _repository.SaveUsage(ledger.Entries);
                        break;
                }
                committed++;
                _usageSaveError = null;
            }
            catch (Exception error)
            {
                _usageSaveError = "用量记录未保存：" + error.Message;
                break;
            }
        }
        if (committed > 0) _pendingUsage.RemoveRange(0, committed);
        if (oldStateError != _stateSaveError || oldUsageError != _usageSaveError)
        {
            var notice = new WorkspaceManager.StorageNotice(StateError: _stateSaveError, UsageError: _usageSaveError);
            CrewNotifications.PostStorageFailure(notice);
        }
    }

    public Task<List<string>> FlushPersistence() => Exclusive(() =>
    {
        CommitPendingWrites();
        var errors = new List<string>();
        if (_stateSaveError is { } stateError) errors.Add(stateError);
        if (_usageSaveError is { } usageError) errors.Add(usageError);
        return Task.FromResult(errors);
    });

    public Task<bool> FlushChatBeforeRunning() => Exclusive(() =>
    {
        CommitPendingWrites();
        return Task.FromResult(_profileLock is not null && _stateSaveError is null);
    });

    public Task SaveUndoState(PersistedAppState state) => Exclusive(() =>
    {
        if (_repository is null || _profileLock is null)
        {
            throw new LocalSQLiteException("存储不可用");
        }
        _repository.SaveState(state);
        _pendingState = null;
        return Task.CompletedTask;
    });
}
