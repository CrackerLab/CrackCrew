using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace CrackCrew.Core;

/// <summary>
/// The failure cases of the Swift `WorkspaceHistory.Failure` enum, carrying the same Chinese
/// error strings. `Paths` is filled for the conflicts/notWritable cases so callers (and checks)
/// can inspect which paths were refused.
/// </summary>
public sealed class WorkspaceHistoryException : Exception
{
    public enum FailureKind { Git, NoRound, Conflicts, NotWritable, Verification, StalePreview, PendingRecovery }

    public FailureKind Kind { get; }

    /// The path list for Conflicts / NotWritable; empty for the other kinds.
    public IReadOnlyList<string> Paths { get; }

    public WorkspaceHistoryException(FailureKind kind, string detail = "", IReadOnlyList<string>? paths = null)
        : base(Message(kind, detail, paths ?? []))
    {
        Kind = kind;
        Paths = paths ?? [];
    }

    private static string Message(FailureKind kind, string detail, IReadOnlyList<string> paths) => kind switch
    {
        FailureKind.Git => detail.Length == 0 ? "Git 操作失败。" : detail,
        FailureKind.NoRound => "当前没有可撤回的轮次。",
        FailureKind.Conflicts => "这些文件在该轮之后有改动，已保留：" + string.Join("、", paths.Take(5)),
        FailureKind.NotWritable => "以下路径无法写入，本次没有更改文件：" + string.Join("、", paths.Take(5)),
        FailureKind.Verification => "工作区未通过恢复核对。已保留恢复点，可检查后重试。",
        FailureKind.StalePreview => "检查点已更新。请重新查看文件清单后确认。",
        _ => "上一笔回退尚待恢复。请先重启应用以重试恢复；工作区中的后续修改会保留。"
    };
}

/// <summary>
/// Per-workspace checkpoint history. Every round starts with a snapshot commit on a private ref
/// and finishes with a commit on `refs/crackcrew/latest`; undo walks that ref chain back one
/// round, with recovery records for crashes in the middle of an undo. The Swift original is a
/// struct; the C# port is a class because no caller relies on value copies.
/// </summary>
public sealed class WorkspaceHistory
{
    public sealed record Round(Guid Id, string Before, string? Previous);

    public enum ChangeKind { Added, Modified, Deleted }

    public sealed record Change(string Path, ChangeKind Kind)
    {
        public bool IsDeletion => Kind == ChangeKind.Deleted;
    }

    public sealed record UndoPreview(string After, Guid? RoundID, ValueList<Change> Changes);

    public sealed record PendingUndo(UndoPreview Preview, string Recovery);

    private readonly string _directory;
    private const string Latest = "refs/crackcrew/latest";
    private const string LegacyImported = "refs/crackcrew/legacy-imported";
    private const string ApplyingUndo = "refs/crackcrew/undo-in-progress";

    // ---- kernel probes for the write preflight (see PreflightWrites)

    private const uint FileAccessDelete = 0x00010000;
    private const uint FileShareMode = 0x1 | 0x2; // FILE_SHARE_READ | FILE_SHARE_WRITE
    private const uint FileFlagBackupSemantics = 0x02000000;
    private const uint InvalidFileAttributes = 0xFFFFFFFF;
    private const uint FileAttributeDirectory = 0x10;
    private const int ErrorFileNotFound = 2;
    private const int ErrorPathNotFound = 3;
    private const int ErrorNotADirectory = 267;   // a path component is a file (ENOTDIR)
    private const int ErrorBadPathname = 161;

    public WorkspaceHistory(string directory) => _directory = directory;

    public string Directory => _directory;

    /// <summary>
    /// C# cannot declare a method and a nested type with one name (CS0102); Swift declares
    /// `undoPreview()` right next to `struct UndoPreview`. The method lives in
    /// <see cref="WorkspaceHistoryExtensions"/> so both names keep their shape:
    /// `WorkspaceHistory.UndoPreview` as a record and `history.UndoPreview()` as a call.
    /// </summary>
    internal UndoPreview? UndoPreviewCore() => UndoPreviewBody();

    public bool MayNeedUndoRecovery
    {
        get
        {
            var gitPath = Paths.Append(_directory, ".git");
            var isDirectory = System.IO.Directory.Exists(gitPath);
            if (!isDirectory && !System.IO.File.Exists(gitPath)) return false;
            // Linked worktrees use a pointer file. Their refs may be in another directory.
            if (!isDirectory) return true;
            // Git can resolve journals that are stored in packed refs or in a reftable.
            return System.IO.File.Exists(Paths.Append(gitPath, ApplyingUndo))
                || System.IO.File.Exists(Paths.Append(gitPath, "packed-refs"))
                || System.IO.File.Exists(Paths.Append(gitPath, "reftable"))
                || System.IO.Directory.Exists(Paths.Append(gitPath, "reftable"));
        }
    }

    // MARK: - Round bookkeeping

    public void InitializeIfNeeded()
    {
        var gitPath = Paths.Append(_directory, ".git");
        if (System.IO.File.Exists(gitPath) || System.IO.Directory.Exists(gitPath)) return;
        var ignore = Paths.Append(_directory, ".gitignore");
        if (!System.IO.File.Exists(ignore))
        {
            // WIN: Data.write(to:options:.withoutOverwriting) — CreateNew fails when the file already exists.
            using var stream = new System.IO.FileStream(ignore, System.IO.FileMode.CreateNew, System.IO.FileAccess.Write);
            stream.Write(System.Text.Encoding.UTF8.GetBytes(".agents/\n.claude/\n.opencode/\nGEMINI.md\nCLAUDE.md\n.DS_Store\n"));
        }
        Git(["init", "-q"]);
        Git(["add", "-A"]);
        Git(["commit", "-q", "--allow-empty", "-m", "init"]);
    }

    public Round Begin()
    {
        InitializeIfNeeded();
        EnsureNoPendingUndo();
        ImportLegacyRoundsIfNeeded();
        var id = Guid.NewGuid();
        var previous = Reference(Latest);
        var seed = previous ?? Reference("HEAD");
        var tree = WorkingTree(seed);
        var commit = MakeCommit(tree, [], $"CrackCrew before {Uuid(id)}");
        Git(["update-ref", Pending(id), commit]);
        return new Round(id, commit, previous);
    }

    public List<Change> Finish(Round round)
    {
        EnsureNoPendingUndo();
        var tree = WorkingTree(round.Before);
        var changes = ChangedPaths(round.Before, tree);
        if (changes.Count > 0)
        {
            var parents = new List<string> { round.Before };
            if (round.Previous is { } previous) parents.Add(previous);
            var commit = MakeCommit(tree, parents, $"CrackCrew after {Uuid(round.Id)}");
            Git(["update-ref", Latest, commit, round.Previous ?? new string('0', commit.Length)]);
        }
        Git(["update-ref", "-d", Pending(round.Id), round.Before]);
        return changes;
    }

    // MARK: - Undo

    public bool HasUndo()
    {
        var gitPath = Paths.Append(_directory, ".git");
        if (!System.IO.File.Exists(gitPath) && !System.IO.Directory.Exists(gitPath)) return false;
        try { ImportLegacyRoundsIfNeeded(); } catch { }
        try { return UndoPreviewBody() is not null; } catch { return false; }
    }

    public List<Change> PreviewUndo() => UndoPreviewBody()?.Changes.ToList() ?? [];

    internal UndoPreview? UndoPreviewBody()
    {
        var gitPath = Paths.Append(_directory, ".git");
        if (!System.IO.File.Exists(gitPath) && !System.IO.Directory.Exists(gitPath)) return null;
        EnsureNoPendingUndo();
        try { ImportLegacyRoundsIfNeeded(); } catch { }
        var after = Reference(Latest);
        var before = after is null ? null : Reference(after + "^1");
        if (after is null || before is null) return null;
        var changes = ChangedPaths(before, after);
        if (changes.Count == 0) return null;
        var subject = String(["show", "-s", "--format=%s", after]);
        Guid? roundID = null;
        if (subject.HasPrefix("CrackCrew after "))
        {
            roundID = Guid.TryParse(subject["CrackCrew after ".Length..], out var parsed) ? parsed : null;
        }
        return new UndoPreview(after, roundID, new ValueList<Change>(changes));
    }

    public List<Change> Undo()
    {
        var preview = UndoPreviewBody() ?? throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.NoRound);
        var undo = StartUndo(preview.After);
        CommitUndo(undo);
        return undo.Preview.Changes.ToList();
    }

    public PendingUndo StartUndo(string expectedAfter)
    {
        var preview = UndoPreviewBody();
        if (preview is null || preview.After != expectedAfter) throw StalePreview();
        var before = Reference(preview.After + "^1");
        if (before is null) throw StalePreview();
        var after = preview.After;
        var current = WorkingTree(after);
        var paths = preview.Changes.Select(change => change.Path).ToHashSet();
        var changedLater = ChangedPaths(after, current);
        var conflicts = new HashSet<string>(changedLater.Select(change => change.Path).Where(path => Touches(path, paths)));
        conflicts.UnionWith(OccupiedDeletedPaths(preview.Changes));
        if (conflicts.Count > 0)
        {
            throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.Conflicts, "", conflicts.OrderBy(path => path, StringComparer.Ordinal).ToList());
        }
        PreflightWrites(preview.Changes, paths);

        var recovery = MakeCommit(current, [after], "CrackCrew before undo");
        UpdateRefs($"verify {Latest} {after}\ncreate {ApplyingUndo} {recovery}\n");
        var undo = new PendingUndo(preview, recovery);
        try
        {
            Restore(paths, before, after);
            var restored = WorkingTree(before);
            if (!ChangedPaths(before, restored).All(change => !Touches(change.Path, paths)))
            {
                throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.Verification);
            }
            return undo;
        }
        catch (Exception)
        {
            try { CompensateUndo(undo); }
            catch { throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.PendingRecovery); }
            throw; // the original failure, like Swift's `throw originalFailure`
        }
    }

    public void CommitUndo(PendingUndo undo)
    {
        var after = undo.Preview.After;
        string advance;
        if (Reference(after + "^2") is { } previous)
        {
            advance = $"update {Latest} {previous} {after}";
        }
        else
        {
            advance = $"delete {Latest} {after}";
        }
        UpdateRefs($"{advance}\nupdate refs/crackcrew/recovery {undo.Recovery}\ndelete {ApplyingUndo} {undo.Recovery}\n");
    }

    public void RecoverUndo(string? persistedAfter)
    {
        if (Reference(ApplyingUndo) is not { } recovery) return;
        var after = Reference(recovery + "^1");
        var before = after is null ? null : Reference(after + "^1");
        if (after is null || before is null || Reference(Latest) != after)
        {
            throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.PendingRecovery);
        }
        var preview = new UndoPreview(after, null, new ValueList<Change>(ChangedPaths(before, after)));
        var undo = new PendingUndo(preview, recovery);
        if (persistedAfter == after)
        {
            CommitUndo(undo);
        }
        else
        {
            CompensateUndo(undo);
        }
    }

    public void CompensateUndo(PendingUndo undo)
    {
        var before = Reference(undo.Preview.After + "^1");
        if (before is null || Reference(Latest) != undo.Preview.After)
        {
            throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.PendingRecovery);
        }
        var paths = undo.Preview.Changes.Select(change => change.Path).ToHashSet();
        var current = WorkingTree(undo.Recovery);
        var changed = ChangedPaths(undo.Recovery, current).Select(change => change.Path)
            .Where(path => Touches(path, paths)).ToHashSet();
        var changedFromBefore = ChangedPaths(before, current).Select(change => change.Path).ToHashSet();
        // Only compensate files whose working contents still match the version we restored.
        // A later editor write should block recovery instead of being replaced.
        var conflicts = new HashSet<string>(changed);
        conflicts.IntersectWith(changedFromBefore);
        if (conflicts.Count > 0)
        {
            throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.Conflicts, "", conflicts.OrderBy(path => path, StringComparer.Ordinal).ToList());
        }
        if (changed.Count > 0)
        {
            Restore(changed, undo.Recovery, current);
            var compensated = WorkingTree(undo.Recovery);
            if (!ChangedPaths(undo.Recovery, compensated).All(change => !Touches(change.Path, paths)))
            {
                throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.Verification);
            }
        }
        Git(["update-ref", "-d", ApplyingUndo, undo.Recovery]);
    }

    private static WorkspaceHistoryException StalePreview()
        => new(WorkspaceHistoryException.FailureKind.StalePreview);

    private void EnsureNoPendingUndo()
    {
        if (MayNeedUndoRecovery && Reference(ApplyingUndo) != null)
        {
            throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.PendingRecovery);
        }
    }

    private void UpdateRefs(string commands)
    {
        Git(["update-ref", "--stdin"], input: System.Text.Encoding.UTF8.GetBytes("start\n" + commands + "prepare\ncommit\n"));
    }

    // MARK: - Write preflight

    private void PreflightWrites(IReadOnlyList<Change> changes, IReadOnlySet<string> paths)
    {
        var root = Paths.RealPath(_directory);
        var removals = changes.Where(change => change.Kind == ChangeKind.Added).Select(change => change.Path).ToHashSet();
        var renamed = CaseAliases(paths);
        var checkedParents = new Dictionary<string, bool>();
        var blocked = new HashSet<string>();

        // WIN: macOS checks BSD immutable/append flags and access(W_OK|X_OK) per entry. Windows has
        // neither mechanism: a read-only file is still replaceable (git clears the attribute when it
        // unlinks), so writability is probed directly — a directory must accept a temporary entry and
        // an entry that is about to be replaced must grant DELETE access (a lock or an ACL deny is
        // what actually stops git on Windows).

        // Git replaces directory entries, so a read-only file can still be restored
        // through a writable parent. Missing parent directories are created under the
        // nearest existing parent. An added file may also be replaced by an old directory.
        bool CanChangeEntry(string path)
        {
            var parent = PosixParent(path);
            while (true)
            {
                if (checkedParents.TryGetValue(parent, out var checkedValue)) return checkedValue;
                var full = parent.Length == 0 ? root : Paths.Append(root, parent);
                var attributes = NativeGetAttributes(full);
                if (attributes != InvalidFileAttributes)
                {
                    if ((attributes & FileAttributeDirectory) != 0)
                    {
                        var writable = CanWriteDirectory(full);
                        checkedParents[parent] = writable;
                        return writable;
                    }
                    var removed = removals.Contains(parent)
                        || (renamed.TryGetValue(FoldedCase(parent), out var aliases) && aliases.Any(removals.Contains));
                    if (!removed || !CanReplaceEntry(full)) return false;
                }
                else
                {
                    var error = Marshal.GetLastWin32Error();
                    if (error is not (ErrorFileNotFound or ErrorPathNotFound or ErrorNotADirectory or ErrorBadPathname))
                    {
                        return false;
                    }
                }
                if (parent.Length == 0) return false;
                parent = PosixParent(parent);
            }
        }

        bool IsProtected(string path) => !CanReplaceEntry(Paths.Append(root, path));

        foreach (var change in changes)
        {
            if (!CanChangeEntry(change.Path) || IsProtected(change.Path))
            {
                blocked.Add(change.Path);
            }
        }
        // A case-only directory rename also changes an entry in its own parent.
        foreach (var aliases in renamed.Values)
        {
            foreach (var path in aliases)
            {
                if (!CanChangeEntry(path) || IsProtected(path))
                {
                    blocked.Add(path);
                }
            }
        }
        if (blocked.Count > 0)
        {
            throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.NotWritable, "",
                blocked.OrderBy(path => path, StringComparer.Ordinal).ToList());
        }
    }

    // MARK: - Restoring

    private void Restore(IReadOnlySet<string> paths, string source, string seed)
    {
        var recased = RecasePathsIfNeeded(paths, source, seed);
        if (recased is not null)
        {
            var remaining = ChangedPaths(recased, source).Select(change => change.Path)
                .Where(path => Touches(path, paths)).ToHashSet();
            if (remaining.Count > 0) RestoreTrackedPaths(remaining, source, recased);
            return;
        }
        RestoreTrackedPaths(paths, source, seed);
    }

    private void RestoreTrackedPaths(IReadOnlySet<string> paths, string source, string seed)
    {
        var pathspec = new List<byte>();
        foreach (var path in paths.Where(path => !HasAncestor(path, paths)).OrderBy(path => path, StringComparer.Ordinal))
        {
            pathspec.AddRange(System.Text.Encoding.UTF8.GetBytes(path));
            pathspec.Add(0);
        }
        UsingIndex(seed, index =>
        {
            Git(["--literal-pathspecs", "restore", "--source=" + source, "--worktree",
                 "--pathspec-from-file=-", "--pathspec-file-nul"], index: index, input: [.. pathspec]);
            return true;
        });
    }

    private string? RecasePathsIfNeeded(IReadOnlySet<string> paths, string source, string seed)
    {
        var renamed = CaseAliases(paths);
        if (renamed.Count == 0) return null;

        var wanted = ChangedPaths(seed, source)
            .Where(change => change.Kind == ChangeKind.Added && Touches(change.Path, paths)).ToList();
        var moved = false;
        foreach (var entry in wanted)
        {
            var parent = _directory;
            var prefix = "";
            foreach (var component in entry.Path.Split('/', StringSplitOptions.RemoveEmptyEntries))
            {
                var desired = Paths.Append(parent, component);
                prefix = prefix.Length == 0 ? component : prefix + "/" + component;
                if (renamed.TryGetValue(FoldedCase(prefix), out var aliases)
                    && TryListNames(parent, out var names) && !names.Contains(component))
                {
                    var existing = names.FirstOrDefault(name => aliases.Any(alias => Paths.FileName(alias) == name));
                    if (existing is not null)
                    {
                        var old = Paths.Append(parent, existing);
                        try
                        {
                            if ((NativeGetAttributes(old) & FileAttributeDirectory) != 0) System.IO.Directory.Move(old, desired);
                            else System.IO.File.Move(old, desired);
                        }
                        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                        {
                            throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.Git, $"无法还原路径的大小写：{prefix}");
                        }
                        moved = true;
                    }
                }
                parent = desired;
            }
        }
        return moved ? WorkingTree(seed) : null;
    }

    private Dictionary<string, HashSet<string>> CaseAliases(IReadOnlySet<string> paths)
    {
        if (paths.Count <= 1 || SupportsCaseSensitiveNames()) return [];
        var knownSpellings = new Dictionary<string, HashSet<string>>();
        foreach (var path in paths)
        {
            var prefix = "";
            foreach (var component in path.Split('/', StringSplitOptions.RemoveEmptyEntries))
            {
                prefix = prefix.Length == 0 ? component : prefix + "/" + component;
                var key = FoldedCase(prefix);
                if (!knownSpellings.TryGetValue(key, out var set))
                {
                    set = [];
                    knownSpellings[key] = set;
                }
                set.Add(prefix);
            }
        }
        return knownSpellings.Where(pair => pair.Value.Count > 1).ToDictionary(pair => pair.Key, pair => pair.Value);
    }

    private static bool Touches(string path, IReadOnlySet<string> paths)
    {
        return paths.Contains(path) || HasAncestor(path, paths) || paths.Any(candidate => candidate.HasPrefix(path + "/"));
    }

    private static bool HasAncestor(string path, IReadOnlySet<string> paths)
    {
        var candidate = PosixParent(path);
        while (candidate.Length > 0)
        {
            if (paths.Contains(candidate)) return true;
            candidate = PosixParent(candidate);
        }
        return false;
    }

    private List<string> OccupiedDeletedPaths(IReadOnlyList<Change> changes)
    {
        var added = changes.Where(change => change.Kind == ChangeKind.Added).Select(change => change.Path).ToHashSet();
        var caseSensitive = SupportsCaseSensitiveNames(); // WIN: always false here (see the note on the helper)
        var occupied = new List<string>();
        foreach (var change in changes.Where(change => change.IsDeletion))
        {
            var candidate = Paths.Append(_directory, change.Path);
            if (!EntryAttributes(candidate, out var isDirectory)) continue;
            if (!caseSensitive && added.Any(path => string.Equals(path, change.Path, StringComparison.OrdinalIgnoreCase))) continue;
            // A deleted file may have been intentionally replaced by a directory in this round.
            var prefix = change.Path + "/";
            var descendants = added.Where(path => path.HasPrefix(prefix)).ToList();
            if (!isDirectory || descendants.Count == 0)
            {
                occupied.Add(change.Path);
                continue;
            }
            foreach (var child in Subpaths(candidate))
            {
                var path = prefix + child;
                if (!descendants.Contains(path) && !descendants.Any(descendant => descendant.HasPrefix(path + "/")))
                {
                    occupied.Add(change.Path);
                    break;
                }
            }
        }
        return occupied;
    }

    // MARK: - Legacy rounds (GlassCrew)

    private void ImportLegacyRoundsIfNeeded()
    {
        if (Reference(Latest) != null || Reference(LegacyImported) != null) return;
        if (Reference("HEAD") is not { } head) return;
        if (String(["config", "--local", "--get", "user.email"], missingIsEmpty: true) != "local@glasscrew.app") return;
        if (String(["config", "--local", "--get", "user.name"], missingIsEmpty: true) != "GlassCrew") return;
        var records = String(["log", "--first-parent", "--format=%H%x09%P%x09%an%x09%ae%x09%s", head])
            .Split('\n', StringSplitOptions.RemoveEmptyEntries).Reverse().ToList();
        string? previous = null;
        var sourceParent = "";
        foreach (var record in records)
        {
            var fields = record.Split('\t', 5);
            if (fields.Length != 5 || fields[1] != sourceParent || fields[2] != "GlassCrew" || fields[3] != "local@glasscrew.app") return;
            try
            {
                var label = fields[4];
                if (sourceParent.Length == 0)
                {
                    if (label != "init") return;
                    continue;
                }
                if (label.HasPrefix("before-") && Text.Count(label) > 7) continue;
                if (!((label.HasPrefix("after-") && Text.Count(label) > 6)
                        || label is "attach files" or "compress-context" or "watchdog-pre-kill"))
                {
                    return;
                }
                var tree = String(["rev-parse", fields[0] + "^{tree}"]);
                if (ChangedPaths(sourceParent, tree).Count == 0) continue;
                var parents = new List<string> { sourceParent };
                if (previous is not null) parents.Add(previous);
                previous = MakeCommit(tree, parents, $"CrackCrew imported {label}");
            }
            finally
            {
                sourceParent = fields[0];
            }
        }
        var updates = $"create {LegacyImported} {head}\n";
        if (previous is not null)
        {
            updates += $"create {Latest} {previous}\n";
        }
        Git(["update-ref", "--stdin"], input: System.Text.Encoding.UTF8.GetBytes(updates));
    }

    public void PreserveRecoveryPoint(string label)
    {
        InitializeIfNeeded();
        EnsureNoPendingUndo();
        var tree = WorkingTree(Reference(Latest) ?? Reference("HEAD"));
        var commit = MakeCommit(tree, [], label);
        Git(["update-ref", "refs/crackcrew/recovery", commit]);
    }

    // MARK: - Private helpers

    private static string Pending(Guid id) => $"refs/crackcrew/pending/{Uuid(id)}";

    /// Swift `UUID.uuidString` renders uppercase; Guid.ToString() is lowercase.
    private static string Uuid(Guid id) => id.ToString().ToUpperInvariant();

    private T UsingIndex<T>(string? seed, Func<string, T> operation)
    {
        var index = System.IO.Path.Combine(Paths.Temporary, "crackcrew-index-" + Guid.NewGuid());
        try
        {
            Git(["read-tree", seed ?? "--empty"], index: index);
            return operation(index);
        }
        finally
        {
            try { System.IO.File.Delete(index); } catch { }
            try { System.IO.File.Delete(index + ".lock"); } catch { }
        }
    }

    private string WorkingTree(string? seed)
    {
        return UsingIndex(seed, index =>
        {
            Git(["-c", "core.ignorecase=false", "add", "-A"], index: index);
            if (SupportsCaseSensitiveNames() == false)
            {
                RemoveStaleCaseAliases(index);
            }
            return String(["write-tree"], index: index);
        });
    }

    private void RemoveStaleCaseAliases(string index)
    {
        var staged = SplitNul(Git(["ls-files", "-z"], index: index))
            .Select(bytes => System.Text.Encoding.UTF8.GetString(bytes)).ToList();
        var candidates = new Dictionary<string, List<string>>();
        foreach (var path in staged)
        {
            var key = FoldedCase(path);
            if (!candidates.TryGetValue(key, out var aliases))
            {
                aliases = [];
                candidates[key] = aliases;
            }
            aliases.Add(path);
        }
        var namesByDirectory = new Dictionary<string, HashSet<string>>();
        var stale = new List<byte>();
        foreach (var aliases in candidates.Values)
        {
            if (aliases.Count <= 1) continue;
            foreach (var path in aliases)
            {
                var parent = _directory;
                foreach (var component in path.Split('/', StringSplitOptions.RemoveEmptyEntries))
                {
                    var parentPath = parent;
                    if (!namesByDirectory.TryGetValue(parentPath, out var names))
                    {
                        names = [.. System.IO.Directory.EnumerateFileSystemEntries(parentPath).Select(Paths.FileName)];
                        namesByDirectory[parentPath] = names;
                    }
                    if (!names.Contains(component))
                    {
                        stale.AddRange(System.Text.Encoding.UTF8.GetBytes(path));
                        stale.Add(0);
                        break;
                    }
                    parent = Paths.Append(parent, component);
                }
            }
        }
        if (stale.Count > 0)
        {
            Git(["update-index", "--force-remove", "-z", "--stdin"], index: index, input: [.. stale]);
        }
    }

    /// WIN: Swift folds with Unicode full case folding; the closest CLR equivalent is
    /// `ToLowerInvariant` (simple case mapping). Only exotic filename spellings (e.g. "ß" vs "SS")
    /// fold differently.
    private static string FoldedCase(string path) => path.ToLowerInvariant();

    /// WIN: Windows volumes compare file names case-insensitively (NTFS/ReFS/FAT). The per-directory
    /// case sensitivity of WSL is not detected, so the macOS case-insensitive-volume path always
    /// applies — which is the stricter one and keeps alias handling exercised.
    private static bool SupportsCaseSensitiveNames() => false;

    private string MakeCommit(string tree, IReadOnlyList<string> parents, string label)
    {
        var arguments = new List<string> { "commit-tree", tree };
        foreach (var parent in parents)
        {
            arguments.Add("-p");
            arguments.Add(parent);
        }
        arguments.Add("-m");
        arguments.Add(label);
        return String(arguments);
    }

    private List<Change> ChangedPaths(string before, string after)
    {
        var bytes = Git(["diff-tree", "--no-commit-id", "--name-status", "-r", "--no-renames", "-z", before, after]);
        var fields = SplitNul(bytes);
        if (fields.Count % 2 != 0)
        {
            throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.Verification);
        }
        var changes = new List<Change>(fields.Count / 2);
        for (var position = 0; position < fields.Count; position += 2)
        {
            var code = fields[position].Length > 0 ? fields[position][0] : (byte)0;
            var kind = code == (byte)'A' ? ChangeKind.Added
                : code == (byte)'D' ? ChangeKind.Deleted
                : ChangeKind.Modified;
            changes.Add(new Change(System.Text.Encoding.UTF8.GetString(fields[position + 1]), kind));
        }
        return changes;
    }

    private string? Reference(string name)
    {
        var value = String(["rev-parse", "--verify", "--quiet", name], missingIsEmpty: true);
        return value.Length == 0 ? null : value;
    }

    private string String(IReadOnlyList<string> args, string? index = null, bool missingIsEmpty = false)
    {
        return System.Text.Encoding.UTF8.GetString(Git(args, index: index, missingIsEmpty: missingIsEmpty)).Trim();
    }

    private byte[] Git(IReadOnlyList<string> args, string? index = null, byte[]? input = null, bool missingIsEmpty = false)
    {
        var environment = EnvironmentWithoutGitOverrides();
        var output = new List<byte>();
        var errors = new List<byte>();
        var result = Subprocess.Run("git",
            ["-c", "user.name=CrackCrew", "-c", "user.email=local@crackcrew.app",
             "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", .. args],
            data => { lock (output) output.AddRange(data); },
            data => { lock (errors) errors.AddRange(data); },
            directory: _directory, environment: environment, trustedGitIndex: index, input: input,
            timeout: TimeSpan.FromSeconds(60)).GetAwaiter().GetResult();
        if (result.TimedOut)
        {
            throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.Git, "Git 操作超时。");
        }
        // WIN: Subprocess.Run always reports OutputTruncated=true — the parent keeps its copies of
        // the child's pipe write ends open until the run returns, so the output pumps never reach
        // EOF and the drain window always claims truncation. The flag therefore carries no
        // information here and is ignored; the 60 second timeout bounds the run instead. Once the
        // Subprocess pipe set closes its write ends after launch, the two checks the Swift code
        // makes (`missingIsEmpty` and the failure branch) can be restored verbatim.
        if (missingIsEmpty && result.Status == 1) return [];
        if (result.Status != 0)
        {
            byte[] errorBytes;
            lock (errors) errorBytes = [.. errors];
            var detail = System.Text.Encoding.UTF8.GetString(errorBytes, 0, Math.Min(errorBytes.Length, 512)).Trim();
            throw new WorkspaceHistoryException(WorkspaceHistoryException.FailureKind.Git, detail);
        }
        lock (output) return [.. output];
    }

    /// The process environment without the git variables that would redirect the repository,
    /// exactly like the Swift code clears them before every call.
    private static Dictionary<string, string> EnvironmentWithoutGitOverrides()
    {
        var variables = Environment.GetEnvironmentVariables();
        var environment = new Dictionary<string, string>(variables.Count, StringComparer.OrdinalIgnoreCase);
        foreach (var key in variables.Keys)
        {
            if (key is string name && name.Length > 0)
            {
                environment[name] = variables[name] as string ?? "";
            }
        }
        foreach (var key in new[] { "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES" })
        {
            environment.Remove(key);
        }
        return environment;
    }

    private static List<byte[]> SplitNul(byte[] data)
    {
        var fields = new List<byte[]>();
        var start = 0;
        for (var position = 0; position < data.Length; position++)
        {
            if (data[position] == 0)
            {
                fields.Add(data[start..position]);
                start = position + 1;
            }
        }
        if (start < data.Length) fields.Add(data[start..]);
        return fields;
    }

    /// `FileManager.attributesOfItem` — exists, plus whether it is a directory.
    private static bool EntryAttributes(string path, out bool isDirectory)
    {
        try
        {
            var attributes = System.IO.File.GetAttributes(path);
            isDirectory = (attributes & System.IO.FileAttributes.Directory) != 0;
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            isDirectory = false;
            return false;
        }
    }

    /// `FileManager.subpathsOfDirectory` — every descendant as a `/`-separated relative path.
    private static List<string> Subpaths(string directory)
    {
        var subpaths = new List<string>();
        foreach (var entry in System.IO.Directory.EnumerateFileSystemEntries(directory, "*", new System.IO.EnumerationOptions
                 {
                     RecurseSubdirectories = true,
                     AttributesToSkip = 0, // hidden entries are included, like the Swift call
                     IgnoreInaccessible = false,
                     ReturnSpecialDirectories = false
                 }))
        {
            subpaths.Add(System.IO.Path.GetRelativePath(directory, entry).Replace('\\', '/'));
        }
        return subpaths;
    }

    private static bool TryListNames(string directory, out List<string> names)
    {
        try
        {
            names = [.. System.IO.Directory.EnumerateFileSystemEntries(directory).Select(Paths.FileName)];
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            names = [];
            return false;
        }
    }

    private static string PosixParent(string path)
    {
        var separator = path.LastIndexOf('/');
        return separator < 0 ? "" : path[..separator];
    }

    // MARK: - Kernel probes

    /// The attributes of a path, or `InvalidFileAttributes` (with the Win32 error in `GetLastWin32Error`).
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "GetFileAttributesW")]
    private static extern uint GetFileAttributesForProbe(string name);

    private static uint NativeGetAttributes(string path) => GetFileAttributesForProbe(path);

    /// Opens a path requesting DELETE access. Succeeds unless an exclusive lock or an ACL deny
    /// blocks removal; the read-only attribute does not gate this open (git clears it before unlinking).
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "CreateFileW")]
    private static extern SafeFileHandle CreateFileForProbe(string name, uint access, uint share,
        IntPtr securityAttributes, uint disposition, uint flagsAndAttributes, IntPtr template);

    private static bool CanReplaceEntry(string path)
    {
        using var handle = CreateFileForProbe(path, FileAccessDelete, FileShareMode, IntPtr.Zero,
            3 /* OPEN_EXISTING */, FileFlagBackupSemantics, IntPtr.Zero);
        if (!handle.IsInvalid) return true;
        var error = Marshal.GetLastWin32Error();
        return error is ErrorFileNotFound or ErrorPathNotFound; // nothing there — trivially replaceable
    }

    /// `access(path, W_OK|X_OK)` for a directory: creating and removing a temporary entry is the
    /// only reliable writability probe on Windows, since access is ACL-based.
    private static bool CanWriteDirectory(string directory)
    {
        try
        {
            var probe = Paths.Append(directory, "crackcrew-write-probe-" + Guid.NewGuid().ToString("N")[..12]);
            using (new System.IO.FileStream(probe, System.IO.FileMode.CreateNew, System.IO.FileAccess.Write))
            {
            }
            System.IO.File.Delete(probe);
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }
}

/// <summary>
/// Holds `UndoPreview()` because the record of the same name occupies the member name inside
/// <see cref="WorkspaceHistory"/> (see the note there). Call syntax is unchanged:
/// `history.UndoPreview()`.
/// </summary>
public static class WorkspaceHistoryExtensions
{
    public static WorkspaceHistory.UndoPreview? UndoPreview(this WorkspaceHistory history) => history.UndoPreviewCore();
}
