// TEMPORARY: replaced by the ported WorkspaceManager.swift. Exists only so the process/sandbox
// infrastructure and the Galaxy engine can be compiled and tested in isolation.
namespace CrackCrew.Core;

public sealed class WorkspaceManager
{
    public static readonly WorkspaceManager Shared = new();

    public string RootURL { get; } = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "CrackCrew");

    public sealed record StorageNotice(string? StateError, string? UsageError);
}
