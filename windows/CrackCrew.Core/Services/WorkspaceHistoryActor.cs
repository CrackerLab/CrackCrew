namespace CrackCrew.Core;

/// <summary>
/// Runs Git commands independently of room metadata, attachment and chat operations.
/// The Swift actor's private serial queue becomes the <see cref="AsyncActor"/> gate; the QoS hint
/// (`.utility`) has no CLR counterpart, so ordering is the only guarantee carried over.
/// </summary>
public sealed class WorkspaceHistoryActor : AsyncActor
{
    public Task<T> Perform<T>(string directory, Func<WorkspaceHistory, T> body)
        => Exclusive(() => Task.FromResult(body(new WorkspaceHistory(directory))));

    public Task<List<string>> RecoverUndoTransactions(List<TaskRoom> rooms, string tasksRoot)
        => Exclusive(() => Task.FromResult(Recover(rooms, tasksRoot)));

    private static List<string> Recover(List<TaskRoom> rooms, string tasksRoot)
    {
        var messages = new List<string>();
        foreach (var room in rooms)
        {
            var directory = Paths.Append(tasksRoot, room.FolderName);
            var history = new WorkspaceHistory(directory);
            if (!history.MayNeedUndoRecovery) continue;
            try
            {
                history.RecoverUndo(room.LastAppliedUndo);
            }
            catch (Exception error)
            {
                messages.Add($"{room.Title} 的检查点回退等待恢复。{error.Message}");
            }
        }
        return messages;
    }
}
