// TEMPORARY: replaced by the ported WorkspaceManager.swift. Exists only so the process/sandbox
// infrastructure can be compiled and tested in isolation.
namespace CrackCrew.Core;

public sealed class WorkspaceManager
{
    public sealed record StorageNotice(string? StateError, string? UsageError);
}
