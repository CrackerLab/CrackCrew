using System.Security.AccessControl;
using System.Security.Principal;
using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Ports of Tests/GlassCrewTests/RollbackChecks.swift — the three WorkspaceHistory checks (the
/// conversation-ownership check needs the OrchestratorStore port) — plus the checkpoint checks of
/// RegressionChecks.swift (legacy round import, undo deletion, overlapping edit). Each check gets
/// its own fresh fixture root.
/// </summary>
[Checks("History")]
public static class HistoryChecks
{
    private static string Fixture()
    {
        var root = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "crackcrew-history-" + Guid.NewGuid().ToString("N")[..12]);
        Directory.CreateDirectory(root);
        return root;
    }

    private static void TryDelete(string root)
    {
        try
        {
            // Git writes loose objects read-only; clear the attribute so the tree can be removed.
            foreach (var file in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories))
            {
                try { File.SetAttributes(file, FileAttributes.Normal); } catch { }
            }
            Directory.Delete(root, true);
        }
        catch { }
    }

    /// Removes a file or a directory, like `FileManager.removeItem`.
    private static void Remove(string path)
    {
        if (Directory.Exists(path)) Directory.Delete(path, true);
        else File.Delete(path);
    }

    private static void Bytes(byte[] expected, byte[] actual, string message)
        => Check.True(expected.SequenceEqual(actual), message);

    /// Runs a plain git command in the fixture (the helper from RollbackChecks.swift).
    private static string CheckpointGit(string[] args, string directory)
    {
        var output = new List<byte>();
        var result = Subprocess.Run("git", args,
            data => { lock (output) output.AddRange(data); },
            directory: directory, timeout: TimeSpan.FromSeconds(10)).GetAwaiter().GetResult();
        Check.Equal(0, result.Status, "checkpoint git " + string.Join(" ", args));
        return System.Text.Encoding.UTF8.GetString([.. output]);
    }

    private static SecurityIdentifier CurrentUser() => WindowsIdentity.GetCurrent().User!;

    private const FileSystemRights DirectoryDenyRights =
        FileSystemRights.CreateFiles | FileSystemRights.CreateDirectories | FileSystemRights.AppendData
        | FileSystemRights.DeleteSubdirectoriesAndFiles | FileSystemRights.Write;

    private const FileSystemRights FileDenyRights =
        FileSystemRights.Delete | FileSystemRights.Write | FileSystemRights.AppendData;

    /// The Windows stand-in for `chmod 0o555` on a directory: deny the current user the rights
    /// needed to add or remove entries (including deleting children).
    private static void DenyDirectoryWrites(string path)
    {
        var info = new DirectoryInfo(path);
        var security = info.GetAccessControl();
        security.AddAccessRule(new FileSystemAccessRule(CurrentUser(), DirectoryDenyRights,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None,
            AccessControlType.Deny));
        info.SetAccessControl(security);
    }

    private static void AllowDirectoryWrites(string path)
    {
        var info = new DirectoryInfo(path);
        var security = info.GetAccessControl();
        security.RemoveAccessRuleAll(new FileSystemAccessRule(CurrentUser(), DirectoryDenyRights,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None,
            AccessControlType.Deny));
        info.SetAccessControl(security);
    }

    /// The Windows stand-in for `chflags(UF_IMMUTABLE)` on a file: Windows lets a child be deleted
    /// whenever its parent grants DeleteSubdirectoriesAndFiles, so the stand-in denies that right on
    /// the directory plus write access on the file itself. `restricted` holds only `b.md`, so the
    /// effect matches an immutable `b.md`.
    private static void DenyFileChanges(string directory, string file)
    {
        var folder = new DirectoryInfo(directory);
        var folderSecurity = folder.GetAccessControl();
        folderSecurity.AddAccessRule(new FileSystemAccessRule(CurrentUser(),
            FileSystemRights.DeleteSubdirectoriesAndFiles,
            InheritanceFlags.None, PropagationFlags.None, AccessControlType.Deny));
        folder.SetAccessControl(folderSecurity);
        var info = new FileInfo(file);
        var security = info.GetAccessControl();
        security.AddAccessRule(new FileSystemAccessRule(CurrentUser(), FileDenyRights,
            InheritanceFlags.None, PropagationFlags.None, AccessControlType.Deny));
        info.SetAccessControl(security);
    }

    private static void AllowFileChanges(string directory, string file)
    {
        var folder = new DirectoryInfo(directory);
        var folderSecurity = folder.GetAccessControl();
        folderSecurity.RemoveAccessRuleAll(new FileSystemAccessRule(CurrentUser(),
            FileSystemRights.DeleteSubdirectoriesAndFiles,
            InheritanceFlags.None, PropagationFlags.None, AccessControlType.Deny));
        folder.SetAccessControl(folderSecurity);
        var info = new FileInfo(file);
        var security = info.GetAccessControl();
        security.RemoveAccessRuleAll(new FileSystemAccessRule(CurrentUser(), FileDenyRights,
            InheritanceFlags.None, PropagationFlags.None, AccessControlType.Deny));
        info.SetAccessControl(security);
    }

    // RollbackChecks.testCheckpointGitIsolationAndRecovery
    [Check("History: git isolation and recovery")]
    public static void CheckpointGitIsolationAndRecovery()
    {
        var root = Fixture();
        try
        {
            var history = new WorkspaceHistory(root);
            var manuscript = Paths.Append(root, "manuscript.md");
            File.WriteAllText(manuscript, "base");
            history.InitializeIfNeeded();
            File.WriteAllText(manuscript, "staged edits");
            CheckpointGit(["add", "--", "manuscript.md"], root);
            var index = Paths.Append(root, ".git", "index");
            var originalIndex = File.ReadAllBytes(index);
            File.WriteAllText(manuscript, "unstaged edits");
            var round = history.Begin();
            Bytes(originalIndex, File.ReadAllBytes(index), "the checkpoint rounds leave the checked-in index alone (begin)");
            File.WriteAllText(manuscript, "AI revision");
            history.Finish(round);
            Bytes(originalIndex, File.ReadAllBytes(index), "the checkpoint rounds leave the checked-in index alone (finish)");
            var first = history.UndoPreview();
            Check.NotNull(first, "first preview");
            Check.Equal(round.Id, first!.RoundID, "first round id");
            var second = history.Begin();
            var newFile = Paths.Append(root, "second.md");
            File.WriteAllText(newFile, "later round");
            history.Finish(second);
            var stale = Check.Throws<WorkspaceHistoryException>(() => history.StartUndo(first.After), "undo with a stale checkpoint");
            Check.True(stale.Kind == WorkspaceHistoryException.FailureKind.StalePreview, "stalePreview kind");
            Check.True(File.Exists(newFile), "second.md survived the stale attempt");
            history.Undo();
            Check.False(File.Exists(newFile), "second.md removed by the undo");
            Check.Equal("AI revision", File.ReadAllText(manuscript), "manuscript restored to the round's start");

            File.WriteAllText(manuscript, "later editor write");
            var conflict = Check.Throws<WorkspaceHistoryException>(() => history.StartUndo(first.After), "undo over a later editor write");
            Check.True(conflict.Kind == WorkspaceHistoryException.FailureKind.Conflicts, "conflicts kind");
            Bytes(originalIndex, File.ReadAllBytes(index), "index still untouched after the conflict");
            Check.Equal("later editor write", File.ReadAllText(manuscript), "the later edit is kept");

            File.WriteAllText(manuscript, "AI revision");
            history.StartUndo(first.After);
            Check.Equal("unstaged edits", File.ReadAllText(manuscript), "restore applied");

            var reopened = new WorkspaceHistory(root);
            CheckpointGit(["pack-refs", "--all"], root);
            Check.False(File.Exists(Paths.Append(root, ".git", "refs", "crackcrew", "undo-in-progress")), "the undo ref is packed away");
            Check.True(reopened.MayNeedUndoRecovery, "packed refs still need recovery");
            var pending = Check.Throws<WorkspaceHistoryException>(() => reopened.Begin(), "begin during pending recovery");
            Check.True(pending.Kind == WorkspaceHistoryException.FailureKind.PendingRecovery, "pendingRecovery kind");
            reopened.RecoverUndo(null);
            Check.Equal("AI revision", File.ReadAllText(manuscript), "unpersisted recovery compensates");
            Check.Equal(first.After, reopened.UndoPreview()?.After, "the round is still undoable after compensation");
            reopened.StartUndo(first.After);
            CheckpointGit(["pack-refs", "--all"], root);
            Check.True(reopened.MayNeedUndoRecovery, "recovery is pending again");
            new WorkspaceHistory(root).RecoverUndo(first.After);
            Check.Equal("unstaged edits", File.ReadAllText(manuscript), "persisted recovery commits");
            Check.False(reopened.HasUndo(), "no undo left");
            Bytes(originalIndex, File.ReadAllBytes(index), "index untouched at the end");
        }
        finally { TryDelete(root); }
    }

    // RollbackChecks.testCheckpointPathTypeAndPartialRecovery
    [Check("History: path type swaps and partial recovery")]
    public static void CheckpointPathTypeAndPartialRecovery()
    {
        var root = Fixture();
        try
        {
            var history = new WorkspaceHistory(root);
            var sameName = Paths.Append(root, "resource");
            var child = Paths.Append(sameName, "content.md");
            File.WriteAllText(sameName, "original file");
            var toDirectory = history.Begin();
            Remove(sameName);
            Directory.CreateDirectory(sameName);
            File.WriteAllText(child, "directory child");
            history.Finish(toDirectory);
            history.Undo();
            Check.Equal("original file", File.ReadAllText(sameName), "the file replaced the directory again");

            Remove(sameName);
            Directory.CreateDirectory(sameName);
            File.WriteAllText(child, "directory child");
            var toFile = history.Begin();
            Remove(sameName);
            File.WriteAllText(sameName, "replacement file");
            history.Finish(toFile);
            history.Undo();
            Check.Equal("directory child", File.ReadAllText(child), "the directory replaced the file again");

            var writable = Paths.Append(root, "a.md");
            var restricted = Paths.Append(root, "restricted");
            Directory.CreateDirectory(restricted);
            var second = Paths.Append(restricted, "b.md");
            File.WriteAllText(writable, "old A");
            File.WriteAllText(second, "old B");
            var round = history.Begin();
            File.WriteAllText(writable, "new A");
            File.WriteAllText(second, "new B");
            history.Finish(round);

            var beforeWrite = File.GetLastWriteTimeUtc(writable);
            // WIN: posixPermissions 0o555 does not exist here — the directory is locked with an ACL instead.
            DenyDirectoryWrites(restricted);
            try
            {
                var blocked = Check.Throws<WorkspaceHistoryException>(() => history.Undo(), "undo into a locked directory");
                Check.True(blocked.Kind == WorkspaceHistoryException.FailureKind.NotWritable, "notWritable kind");
                Check.True(blocked.Paths.SequenceEqual(["restricted/b.md"]),
                    "blocked paths: " + string.Join(", ", blocked.Paths));
            }
            finally { AllowDirectoryWrites(restricted); }
            Check.Equal("new A", File.ReadAllText(writable), "a.md untouched");
            Check.Equal(beforeWrite, File.GetLastWriteTimeUtc(writable), "a.md untouched (mtime)"); // WIN: stands in for the file-number check
            Check.False(history.MayNeedUndoRecovery, "the failed undo left no recovery behind");
            Check.Equal("new B", File.ReadAllText(second), "b.md untouched");
            history.Undo();
            Check.Equal("old A", File.ReadAllText(writable), "a.md restored");
            Check.Equal("old B", File.ReadAllText(second), "b.md restored");

            var protectedRound = history.Begin();
            File.WriteAllText(writable, "newer A");
            File.WriteAllText(second, "newer B");
            history.Finish(protectedRound);
            // WIN: chflags(UF_IMMUTABLE) does not exist here — see DenyFileChanges for the stand-in.
            DenyFileChanges(restricted, second);
            try
            {
                var blockedAgain = Check.Throws<WorkspaceHistoryException>(() => history.Undo(), "undo into an immutable file");
                Check.True(blockedAgain.Kind == WorkspaceHistoryException.FailureKind.NotWritable, "notWritable kind (protected file)");
                Check.True(blockedAgain.Paths.SequenceEqual(["restricted/b.md"]),
                    "blocked paths again: " + string.Join(", ", blockedAgain.Paths));
            }
            finally { AllowFileChanges(restricted, second); }
            Check.Equal("newer A", File.ReadAllText(writable), "a.md untouched again");
            Check.False(history.MayNeedUndoRecovery, "still no recovery left behind");
            // A read-only file is not protected: git unlinks and rewrites it through the writable parent.
            File.SetAttributes(second, FileAttributes.ReadOnly);
            history.Undo();
            Check.Equal("old B", File.ReadAllText(second), "read-only b.md restored");
        }
        finally { TryDelete(root); }
    }

    // RollbackChecks.testCheckpointPreservesCaseOnlyRenames
    [Check("History: case-only renames are preserved")]
    public static void CheckpointPreservesCaseOnlyRenames()
    {
        var root = Fixture();
        try
        {
            var history = new WorkspaceHistory(root);
            var original = Paths.Append(root, "Folder");
            var renamed = Paths.Append(root, "folder");
            var temporary = Paths.Append(root, "staging-name");
            Directory.CreateDirectory(original);
            File.WriteAllText(Paths.Append(original, "Example.md"), "draft");
            var round = history.Begin();
            Directory.Move(original, temporary);
            Directory.Move(temporary, renamed);
            File.Move(Paths.Append(renamed, "Example.md"), temporary);
            File.Move(temporary, Paths.Append(renamed, "example.md"));
            File.WriteAllText(Paths.Append(renamed, "example.md"), "revised");
            var changed = history.Finish(round);
            Check.True(changed.Select(change => change.Path).ToHashSet()
                .SetEquals(["Folder/Example.md", "folder/example.md"]), "the round records both spellings");
            history.Undo();
            Check.True(Directory.EnumerateFileSystemEntries(root).Select(Paths.FileName).Contains("Folder"),
                "the directory keeps its recorded case");
            Check.True(Directory.EnumerateFileSystemEntries(original).Select(Paths.FileName).SequenceEqual(["Example.md"]),
                "the file keeps its recorded case");
            Check.Equal("draft", File.ReadAllText(Paths.Append(original, "Example.md")), "content restored");
        }
        finally { TryDelete(root); }
    }

    // RegressionChecks.testUndoHistoryOwnership
    [Check("History: legacy rounds are imported and own the undo stack")]
    public static void UndoHistoryOwnership()
    {
        foreach (var legacy in new[] { false, true })
        {
            var root = Fixture();
            try
            {
                void Git(params string[] arguments)
                {
                    var result = Subprocess.Run("git",
                        ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", .. arguments],
                        static _ => { }, directory: root, timeout: TimeSpan.FromSeconds(30)).GetAwaiter().GetResult();
                    Check.Equal(0, result.Status, "git " + string.Join(" ", arguments));
                }
                Git("init", "-q");
                Git("config", "--local", "user.name", legacy ? "GlassCrew" : "Fixture");
                Git("config", "--local", "user.email", legacy ? "local@glasscrew.app" : "demo@example.invalid");
                var file = Paths.Append(root, "example.txt");
                foreach (var (body, label) in new[] { ("one", "init"), ("two", "after-demo"), ("three", "after-demo") })
                {
                    File.WriteAllText(file, body);
                    Git("add", "--", "example.txt");
                    Git("commit", "-q", "-m", label);
                }
                var history = new WorkspaceHistory(root);
                Check.Equal(legacy, history.HasUndo(), "only the GlassCrew authorship owns the undo stack");
                if (legacy)
                {
                    history.Undo();
                    Check.Equal("two", File.ReadAllText(file), "first undo");
                    history.Undo();
                    Check.Equal("one", File.ReadAllText(file), "second undo");
                }
                Check.False(history.HasUndo(), "no undo left");
                var none = Check.Throws<WorkspaceHistoryException>(() => history.Undo(), "undo without rounds");
                Check.True(none.Kind == WorkspaceHistoryException.FailureKind.NoRound, "noRound kind");
                Check.Equal(legacy ? "one" : "three", File.ReadAllText(file), "final content");
            }
            finally { TryDelete(root); }
        }
    }

    // RegressionChecks.testUndoDeletionAndPreserveUserDraft
    [Check("History: undo restores deletions and preserves user drafts")]
    public static void UndoDeletionAndPreserveUserDraft()
    {
        var root = Fixture();
        try
        {
            var tracked = Paths.Append(root, "previous.txt");
            File.WriteAllText(tracked, "previous round");
            var history = new WorkspaceHistory(root);
            var round = history.Begin();
            File.Delete(tracked);
            var created = Paths.Append(root, "new.txt");
            File.WriteAllText(created, "new artifact");
            var changes = history.Finish(round);
            Check.True(changes.Select(change => change.Path).ToHashSet().SetEquals(["previous.txt", "new.txt"]),
                "the round records the deletion and the addition");
            Check.True(changes.Any(change => change.Path == "previous.txt" && change.IsDeletion), "previous.txt is a deletion");
            var preview = history.PreviewUndo();
            Check.True(preview.Any(change => change.Path == "previous.txt" && change.Kind == WorkspaceHistory.ChangeKind.Deleted),
                "the preview shows the deletion");
            Check.True(preview.Any(change => change.Path == "new.txt" && change.Kind == WorkspaceHistory.ChangeKind.Added),
                "the preview shows the addition");

            var personal = Paths.Append(root, "personal.txt");
            File.WriteAllText(personal, "draft");
            Check.True(history.HasUndo(), "has undo");
            history.Undo();
            Check.Equal("previous round", File.ReadAllText(tracked), "the deletion is undone");
            Check.False(File.Exists(created), "the artifact is removed");
            Check.Equal("draft", File.ReadAllText(personal), "an unrelated user draft is preserved");
            Check.False(history.HasUndo(), "no undo left");
        }
        finally { TryDelete(root); }
    }

    // RegressionChecks.testUndoRefusesOverlappingEdit
    [Check("History: undo refuses overlapping user edits")]
    public static void UndoRefusesOverlappingEdit()
    {
        var root = Fixture();
        try
        {
            var file = Paths.Append(root, "work.txt");
            File.WriteAllText(file, "before");
            var history = new WorkspaceHistory(root);
            var round = history.Begin();
            File.WriteAllText(file, "agent");
            history.Finish(round);
            File.WriteAllText(file, "user");
            var conflict = Check.Throws<WorkspaceHistoryException>(() => history.Undo(), "overlapping edit");
            Check.True(conflict.Kind == WorkspaceHistoryException.FailureKind.Conflicts, "conflicts kind");
            Check.Equal("user", File.ReadAllText(file), "the user's later edit takes precedence");
        }
        finally { TryDelete(root); }
    }
}
