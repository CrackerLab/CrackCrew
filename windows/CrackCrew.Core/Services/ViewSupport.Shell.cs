namespace CrackCrew.Core;

/// <summary>
/// Seed helpers for the Windows shell previews (CRACKCREW_PREVIEW=*). The store keeps the runtime
/// states and the checkpoint preview internal, and `InternalsVisibleTo` lists the historical
/// "CrackCrew.App" assembly name while the app assembly ships as "CrackCrew" — so the previews reach
/// the two seams through these public wrappers instead of touching store internals directly.
/// Production code does not call them; they exist only so the fixture store can show a running room
/// and a checkpoint preview.
/// </summary>
public static class ViewSupportShell
{
    /// The `SetRuntime` seam — marks one member of one room as busy/idle for the preview fixture.
    public static void SetRuntimeState(OrchestratorStore store, AgentRuntimeState state, string agentId,
        Guid roomId) => store.SetRuntime(state, agentId, roomId);

    /// The `checkpointPreview` seam — installs a fake last-round undo preview for the preview fixture.
    public static void SetCheckpointPreview(OrchestratorStore store, Guid roomId,
        WorkspaceHistory.UndoPreview preview) => store.CheckpointPreviewValue = new OrchestratorStore.CheckpointPreview(roomId, preview);
}
