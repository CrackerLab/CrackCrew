using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace CrackCrew.Core;

/// <summary>
/// Concurrency primitives that stand in for Swift's actor model and @MainActor.
///
/// Swift `actor` → `sealed class X : AsyncActor`, each public method wrapped in `Exclusive(...)`.
/// Swift `nonisolated func schedule…` on an actor → a plain method that enqueues onto the gate.
/// </summary>
public abstract class AsyncActor
{
    private readonly SemaphoreSlim _gate = new(1, 1);

    /// Runs `body` with exclusive access to this actor's state, like an isolated actor method.
    ///
    /// Unlike a Swift actor this gate is NOT reentrant across suspension: an `Exclusive` body that
    /// awaits another `Exclusive` method of the same actor (directly, or via a callback that lands
    /// back on this actor) deadlocks. Route internal call chains to non-gated private methods, the
    /// way the ported actors do. Swift frees the actor at each suspension, so a straightforward
    /// transliteration of reentrant Swift code will hang here.
    protected async Task<T> Exclusive<T>(Func<Task<T>> body)
    {
        await _gate.WaitAsync().ConfigureAwait(false);
        try
        {
            return await body().ConfigureAwait(false);
        }
        finally
        {
            _gate.Release();
        }
    }

    protected Task Exclusive(Func<Task> body) => Exclusive(async () =>
    {
        await body().ConfigureAwait(false);
        return true;
    });

    /// Fire-and-forget variant for `nonisolated` enqueue methods: returns before the work runs,
    /// but the work is queued ahead of anything enqueued after it (same ordering guarantee as Swift).
    protected void Enqueue(Func<Task> body)
    {
        _ = Exclusive(async () =>
        {
            await body().ConfigureAwait(false);
            return true;
        });
    }

    /// Awaits until every previously enqueued unit of work has completed.
    protected Task WhenIdle() => Exclusive(() => Task.CompletedTask);
}

/// <summary>
/// Stands in for the Swift @MainActor global executor.
/// The WPF application configures its dispatcher synchronization context at startup; without a
/// context (unit checks, console tools) everything runs inline on the calling thread.
/// </summary>
public static class MainActor
{
    private static SynchronizationContext? _context;

    public static void Configure(SynchronizationContext context) => _context = context;

    public static bool IsCurrent => _context is null || SynchronizationContext.Current == _context;

    /// Runs `body` on the main actor and awaits its completion.
    public static Task Run(Func<Task> body) => Run(async () => { await body().ConfigureAwait(true); return true; });

    public static Task<T> Run<T>(Func<Task<T>> body)
    {
        if (IsCurrent) return body();

        var completion = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        _context!.Post(async _ =>
        {
            try
            {
                completion.SetResult(await body().ConfigureAwait(true));
            }
            catch (Exception error)
            {
                completion.SetException(error);
            }
        }, null);
        return completion.Task;
    }

    /// `DispatchQueue.main.async`
    public static void Post(Action action)
    {
        if (IsCurrent)
        {
            action();
            return;
        }
        _context!.Post(_ => action(), null);
    }
}

/// ObservableObject + @Published for the store. All members are main-actor confined, exactly like the Swift store.
public abstract class ObservableObject : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;

    protected bool SetProperty<T>(ref T storage, T value, [CallerMemberName] string? name = null)
    {
        if (EqualityComparer<T>.Default.Equals(storage, value)) return false;
        storage = value;
        PostPropertyChanged(name);
        return true;
    }

    protected void RaiseChanged([CallerMemberName] string? name = null) => PostPropertyChanged(name);

    /// <summary>
    /// The notifications must reach subscribers on the main actor: live properties are also mutated
    /// from background jobs (the 33 ms stream poller, the galaxy index refresh), and every view
    /// touches visuals in its handler. On the Swift side the store is @MainActor-confined, so the
    /// raise always happened on the main actor; here the hop happens here, at the raise.
    /// </summary>
    private void PostPropertyChanged(string? name)
    {
        try
        {
            MainActor.Post(() => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name)));
        }
        catch
        {
            // The dispatcher is gone (app quitting mid-stream) — nothing left to notify.
        }
    }
}

/// `NotificationCenter.default.post(name:)` for the core layer.
public static class CrewNotifications
{
    /// Raised for WorkspaceManager.storageFailure with a WorkspaceManager.StorageNotice payload.
    public static event Action<WorkspaceManager.StorageNotice>? StorageFailure;

    public static void PostStorageFailure(WorkspaceManager.StorageNotice notice)
    {
        var handlers = StorageFailure;
        if (handlers is null) return;
        MainActor.Post(() => handlers(notice));
    }
}
