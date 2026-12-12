namespace CrackCrew.Core;

/// <summary>
/// Watches a workspace root and reports batches of changed paths plus a "must rescan" flag —
/// the port of the FSEvents stream.
///
/// WIN: FSEvents becomes `System.IO.FileSystemWatcher` (file-name, directory-name and last-write
/// notifications, subdirectories included). Events are batched with the same 0.3 s latency the
/// Swift stream was created with: the first event starts the window, the flush delivers everything
/// collected since. Watch-root changes and delivery overflows (FSEvents' `mustScanSubDirs` /
/// `rootChanged` flags) surface as the watcher's Error event and are reported as a rescan.
/// </summary>
public sealed class WorkspaceChangeMonitor : IDisposable
{
    private static readonly TimeSpan Latency = TimeSpan.FromMilliseconds(300);

    private readonly Action<List<string>, bool> _report;
    private readonly object _gate = new();
    private readonly HashSet<string> _pending = new(StringComparer.OrdinalIgnoreCase);
    private System.Threading.Timer? _timer;
    private FileSystemWatcher? _watcher;
    private bool _mustRescan;
    private bool _flushScheduled;

    /// <param name="root">The directory to watch.</param>
    /// <param name="report">Called on a background thread with the batched absolute paths; the
    /// callback is expected to hop to the main actor itself, like the Swift call sites do.</param>
    public WorkspaceChangeMonitor(string root, Action<List<string>, bool> report)
    {
        _report = report;
        FileSystemWatcher watcher;
        try
        {
            watcher = new FileSystemWatcher(root)
            {
                NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite,
                IncludeSubdirectories = true,
                // A larger buffer trades memory for fewer overflow rescans.
                InternalBufferSize = 64 * 1024
            };
        }
        catch (Exception error) when (error is IOException or ArgumentException)
        {
            // A failed FSEventStreamCreate left the Swift monitor inert as well.
            return;
        }
        watcher.Created += (_, eventArgs) => OnEvent(eventArgs.FullPath);
        watcher.Deleted += (_, eventArgs) => OnEvent(eventArgs.FullPath);
        watcher.Changed += (_, eventArgs) => OnEvent(eventArgs.FullPath);
        watcher.Renamed += (_, eventArgs) =>
        {
            OnEvent(eventArgs.OldFullPath);
            OnEvent(eventArgs.FullPath);
        };
        watcher.Error += (_, _) => ScheduleRescan();
        try
        {
            watcher.EnableRaisingEvents = true;
        }
        catch (Exception error) when (error is IOException or ObjectDisposedException)
        {
            watcher.Dispose();
            return;
        }
        _watcher = watcher;
    }

    private void OnEvent(string path)
    {
        lock (_gate)
        {
            _pending.Add(path);
            if (_flushScheduled) return;
            _flushScheduled = true;
            _timer ??= new Timer(Flush, null, Timeout.Infinite, Timeout.Infinite);
            _timer.Change(Latency, Timeout.InfiniteTimeSpan);
        }
    }

    private void ScheduleRescan()
    {
        lock (_gate)
        {
            _mustRescan = true;
            if (_flushScheduled) return;
            _flushScheduled = true;
            _timer ??= new Timer(Flush, null, Timeout.Infinite, Timeout.Infinite);
            _timer.Change(Latency, Timeout.InfiniteTimeSpan);
        }
    }

    private void Flush(object? state)
    {
        List<string> paths;
        bool mustRescan;
        lock (_gate)
        {
            paths = [.. _pending];
            _pending.Clear();
            mustRescan = _mustRescan;
            _mustRescan = false;
            _flushScheduled = false;
        }
        if (paths.Count > 0 || mustRescan)
        {
            _report(paths, mustRescan);
        }
    }

    /// <summary>
    /// The Swift monitor tore the stream down in `deinit`; the CLR has no deterministic destructor,
    /// so the owner disposes the monitor when the workspace is closed.
    /// </summary>
    public void Dispose()
    {
        System.Threading.Timer? timer;
        lock (_gate)
        {
            timer = _timer;
            _timer = null;
        }
        timer?.Dispose();
        _watcher?.Dispose();
        _watcher = null;
    }
}
