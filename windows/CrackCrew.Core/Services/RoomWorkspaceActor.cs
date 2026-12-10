using System.Runtime.InteropServices;
using System.Text;

namespace CrackCrew.Core;

/// <summary>
/// Serializes room files and caches independently of SQLite and Git subprocesses.
/// </summary>
public sealed class RoomWorkspaceActor : AsyncActor
{
    private readonly string _rootURL;
    private readonly string _tasksRootURL;
    private readonly string _sharedSkillsURL;
    private readonly string _globalMemoryURL;
    private readonly WorkspaceHistoryActor _history;
    private readonly Dictionary<string, Task> _pendingRoomInits = new(StringComparer.Ordinal);
    private readonly Dictionary<string, WorkspaceFileInventory> _fileInventories = new(StringComparer.Ordinal);

    public RoomWorkspaceActor(string rootURL, string tasksRootURL, string sharedSkillsURL, string globalMemoryURL,
        WorkspaceHistoryActor history)
    {
        _rootURL = rootURL;
        _tasksRootURL = tasksRootURL;
        _sharedSkillsURL = sharedSkillsURL;
        _globalMemoryURL = globalMemoryURL;
        _history = history;
    }

    public Task PrepareProfile() => Exclusive(() =>
    {
        Directory.CreateDirectory(_tasksRootURL);
        Directory.CreateDirectory(_sharedSkillsURL);
        SeedStarterFilesIfNeeded();
        return Task.CompletedTask;
    });

    private static readonly string InitialMemory = string.Join("\n",
    [
        "# 全局长期记忆（所有 AI 同事共享）",
        "",
        "- 沟通偏好：结论优先、简短自然、像共事同事一样说话；不堆砌无用客套。",
        "- 协作习惯：最终交付尽量可直接复制或直接打开查看；区分已验证事实与待确认事项。",
    ]) + "\n";

    private static readonly string SkillsReadme = string.Join("\n",
    [
        "# CrackCrew 共享 Skill 库",
        "",
        "把任何标准 `SKILL.md` 技能文件夹（例如 `my-skill/SKILL.md`）放进这个目录，",
        "CrackCrew 会自动通过软链接同步给所有新任务的 `agy`（Neon）、`codex`（GPT）、`opencode`（DeepSeek）和 `claude`。",
        "",
        "注意：只放通用方法论/脚本类 Skill；强绑定单一厂商专属工具的 Skill 留在原厂目录即可。",
    ]) + "\n";

    private void SeedStarterFilesIfNeeded()
    {
        if (!File.Exists(_globalMemoryURL))
        {
            try { WriteAtomically(_globalMemoryURL, InitialMemory); } catch { }
        }

        var skillsReadme = Paths.Append(_sharedSkillsURL, "README.md");
        if (!File.Exists(skillsReadme))
        {
            try { WriteAtomically(skillsReadme, SkillsReadme); } catch { }
        }
    }

    public static string ReadGlobalMemory(string url)
    {
        try { return File.ReadAllText(url); }
        catch { return ""; }
    }

    public Task<string> ReadGlobalMemory() => Exclusive(() =>
        Task.FromResult(ReadGlobalMemory(_globalMemoryURL)));

    public void ScheduleGlobalMemorySave(string text)
    {
        Enqueue(() =>
        {
            SaveGlobalMemory(text);
            return Task.CompletedTask;
        });
    }

    public void SaveGlobalMemory(string text)
    {
        try { WriteAtomically(_globalMemoryURL, text); } catch { }
    }

    public Task SaveGlobalMemoryAsync(string text) => Exclusive(() =>
    {
        SaveGlobalMemory(text);
        return Task.CompletedTask;
    });

    public static List<string> ListSharedSkillNames(string sharedSkillsURL)
    {
        List<FileSystemInfo> items;
        try
        {
            // `skipsHiddenFiles` — dot-prefixed names and the Hidden attribute are both invisible.
            items = new DirectoryInfo(sharedSkillsURL).EnumerateFileSystemInfos()
                .Where(info => !info.Name.StartsWith('.')
                    && (info.Attributes & FileAttributes.Hidden) == 0)
                .ToList();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return [];
        }
        return items
            .Where(info => File.Exists(Paths.Append(info.FullName, "SKILL.md")))
            .Select(info => info.Name)
            .OrderBy(name => name, StringComparer.Ordinal)
            .ToList();
    }

    public Task<List<string>> ListSharedSkillNames() => Exclusive(() =>
        Task.FromResult(ListSharedSkillNames(_sharedSkillsURL)));

    public void ScheduleRoomInitialization(string dir, IReadOnlyList<AgentConfig> agents)
    {
        Enqueue(() =>
        {
            InitializeRoomInBackground(dir, agents);
            return Task.CompletedTask;
        });
    }

    private void InitializeRoomInBackground(string dir, IReadOnlyList<AgentConfig> agents)
    {
        PrepareRoom(dir, agents);
        if (_pendingRoomInits.ContainsKey(dir)) return;

        _pendingRoomInits[dir] = Task.Run(async () =>
        {
            try
            {
                await _history.Perform(dir, history =>
                {
                    history.InitializeIfNeeded();
                    return true;
                }).ConfigureAwait(false);
            }
            catch
            {
                // `try?` — a failing checkpoint engine must not break the room setup.
            }
            Enqueue(() =>
            {
                _pendingRoomInits.Remove(dir);
                return Task.CompletedTask;
            });
        });
    }

    public Task EnsureRoomReady(string dir, IReadOnlyList<AgentConfig> agents)
        => Exclusive(() => EnsureRoomReadyCore(dir, agents));

    private async Task EnsureRoomReadyCore(string dir, IReadOnlyList<AgentConfig> agents)
    {
        if (_pendingRoomInits.TryGetValue(dir, out var pending))
        {
            await pending.ConfigureAwait(false);
        }
        if (!File.Exists(dir) && !Directory.Exists(dir))
        {
            PrepareRoom(dir, agents);
        }
    }

    private void PrepareRoom(string dir, IReadOnlyList<AgentConfig> agents)
    {
        foreach (var folder in new[] { "notes", "attachments" })
        {
            try { Directory.CreateDirectory(Paths.Append(dir, folder)); } catch { }
        }
        SyncRoomInfrastructure(dir, agents);
    }

    // The legacy synchronous entry points share the actor's executor with async callers.
    public T Synchronous<T>(Func<RoomWorkspaceActor, T> operation)
        => Exclusive(() => Task.FromResult(operation(this))).GetAwaiter().GetResult();

    public Task SyncRoomInfrastructureAsync(string dir, IReadOnlyList<AgentConfig> agents)
        => Exclusive(() =>
        {
            SyncRoomInfrastructure(dir, agents);
            return Task.CompletedTask;
        });

    public void SyncRoomInfrastructure(string dir, IReadOnlyList<AgentConfig> agents)
    {
        // 1. Auto-link shared Skill library for agy, codex, opencode (.agents/skills & .opencode/skills) & claude (.claude/skills)
        var dotAgents = Paths.Append(dir, ".agents");
        var dotClaude = Paths.Append(dir, ".claude");
        var dotOpenCode = Paths.Append(dir, ".opencode");
        try { Directory.CreateDirectory(dotAgents); } catch { }
        try { Directory.CreateDirectory(dotClaude); } catch { }
        try { Directory.CreateDirectory(dotOpenCode); } catch { }

        EnsureSymlink(Paths.Append(dotAgents, "skills"), _sharedSkillsURL);
        EnsureSymlink(Paths.Append(dotClaude, "skills"), _sharedSkillsURL);
        EnsureSymlink(Paths.Append(dotOpenCode, "skills"), _sharedSkillsURL);

        // 2. Write lean unified AGENTS.md (read natively by codex, opencode, agy) & link GEMINI.md / CLAUDE.md
        var rosterLines = string.Join("\n", agents.Where(agent => agent.IsEnabled)
            .Select(agent => $"- `@{agent.Handle}`（{agent.Name}）：{agent.RoleSummary}"));

        var memoryText = ReadGlobalMemory(_globalMemoryURL).Trim();
        var skillNames = ListSharedSkillNames(_sharedSkillsURL);
        string skillsSection;
        if (skillNames.Count == 0)
        {
            skillsSection = "";
        }
        else
        {
            var lines = string.Join("\n", skillNames.Select(name => $"- `.agents/skills/{name}/SKILL.md`"));
            skillsSection = "\n## 共享技能库（涉及对应任务时请先读取对应 SKILL.md 并按规范执行）\n"
                + lines
                + "\n（如需读写 PDF/Word/Excel/PPT，可直接调用 `~/CrackCrew/.venv/bin/python`）\n";
        }

        var agentsDoc = string.Join("\n",
        [
            "# CrackCrew 协作规范",
            "",
            "当前工作目录是本任务的共享工作区，所有成员共用此处文件。",
            "",
            "## 成员分工",
            rosterLines,
            "",
            "## 协作约定",
            "1. **单回合闭环（禁空口预告）**：轮到你时，在同一回合内直接完成「读文件 → 落盘修改 → 核对」，**严禁只回复“收到/我先看看/马上改”就结束回合**。",
            "2. **长文落盘、气泡只讲结论**：代码、完整方案与文档直接写入当前目录；独立评审或草稿写入 `notes/<你的名字>-*.md`（避免覆盖他人独立稿件）。群聊全程简体中文、**禁止输出英文工作独白**，只用 3–5 句简洁汇报结论、关键改动与产出文件名。",
            "3. **按需交棒、收尾即止**：普通提及同事不会触发接力；仅当明确需要下一位同事按分工接手时，在最后一行写：",
            "   `[[NEXT: @handle | 具体任务与要读的文件]]`",
            "   每次最多派给一位同事；**如果你是最后一步、任务已达成或需要用户拍板，直接向用户汇报收尾，严禁再写 `[[NEXT]]` 回传总控报备**。",
            "4. **多步任务进度板（仅拆解 ≥2 步复杂任务时使用，普通闲聊/单步问答不要输出）**：",
            "   当你在规划或推进多步协作任务时，可在回复末尾附一块极简任务清单（系统会自动同步到右上角悬浮进度板与 `notes/TODO.md`，并从正文中剥离）：",
            "   ```",
            "   [[TODO]]",
            "   [done] 已完成步骤简述 | @handle",
            "   [doing] 当前进行中步骤 | @handle",
            "   [todo] 下一步待办与预分配 | @handle",
            "   [[/TODO]]",
            "   ```",
            skillsSection,
            "",
            "## 全局长期记忆",
            memoryText,
        ]) + "\n";

        var agentsMD = Paths.Append(dir, "AGENTS.md");
        // Prompt-Cache Preservation: NEVER rewrite AGENTS.md if content is byte-identical!
        // Preserving file mtime & exact bytes keeps every CLI's System Prompt prefix cache hot.
        string? existingDoc;
        try { existingDoc = File.ReadAllText(agentsMD); }
        catch { existingDoc = null; }
        if (existingDoc != agentsDoc
            && (existingDoc is null
                || existingDoc.HasPrefix("# CrackCrew 协作规范")
                || existingDoc.HasPrefix("# GlassCrew 协作规范")))
        {
            try { WriteAtomically(agentsMD, agentsDoc); } catch { }
        }
        EnsureSymlink(Paths.Append(dir, "GEMINI.md"), agentsMD);
        EnsureSymlink(Paths.Append(dir, "CLAUDE.md"), agentsMD);
    }

    /// Reads the structured brief for cross-model context handoff.
    public string? ReadWorkspaceBrief(string dir, int? limit)
    {
        var briefURL = Paths.Append(dir, "notes", "BRIEF.md");
        string text;
        try { text = File.ReadAllText(briefURL); }
        catch { return null; }
        var trimmed = text.Trim();
        if (trimmed.Length == 0) return null;
        return limit is { } value ? Text.Prefix(trimmed, value) : trimmed;
    }

    public Task<string?> ReadWorkspaceBriefAsync(string dir, int? limit)
        => Exclusive(() => Task.FromResult(ReadWorkspaceBrief(dir, limit)));

    /// Compares and replaces the brief in the same file coordination domain.
    public FileCardItem? SaveWorkspaceBrief(string text, string dir, string? previousText)
    {
        var notesDir = Paths.Append(dir, "notes");
        var briefURL = Paths.Append(notesDir, "BRIEF.md");
        try
        {
            Directory.CreateDirectory(notesDir);
            var current = File.Exists(briefURL) ? File.ReadAllText(briefURL).Trim() : "";
            if (current != (previousText ?? "")) return null;
            WriteAtomically(briefURL, text);
            var size = Paths.FileSize(briefURL) ?? Encoding.UTF8.GetByteCount(text);
            return new FileCardItem { FileName = "BRIEF.md", RelativePath = "notes/BRIEF.md", SizeBytes = size };
        }
        catch
        {
            return null;
        }
    }

    public Task<FileCardItem?> SaveWorkspaceBriefAsync(string text, string dir, string? previousText)
        => Exclusive(() => Task.FromResult(SaveWorkspaceBrief(text, dir, previousText)));

    public void WriteWorkspaceTodo(IReadOnlyList<TaskTodoItem> items, string dir)
    {
        var notesDir = Paths.Append(dir, "notes");
        var todoURL = Paths.Append(notesDir, "TODO.md");
        var markdown = ControlProtocolParser.FormatTodoMarkdown(items);
        try { Directory.CreateDirectory(notesDir); } catch { }
        string? existing;
        try { existing = File.ReadAllText(todoURL); }
        catch { existing = null; }
        if (existing != markdown)
        {
            try { WriteAtomically(todoURL, markdown); } catch { }
        }
    }

    public Task WriteWorkspaceTodoAsync(IReadOnlyList<TaskTodoItem> items, string dir)
        => Exclusive(() =>
        {
            WriteWorkspaceTodo(items, dir);
            return Task.CompletedTask;
        });

    public void DeleteWorkspaceTodo(string dir)
    {
        try { File.Delete(Paths.Append(dir, "notes", "TODO.md")); } catch { }
    }

    public Task DeleteWorkspaceTodoAsync(string dir)
        => Exclusive(() =>
        {
            DeleteWorkspaceTodo(dir);
            return Task.CompletedTask;
        });

    public List<TaskTodoItem>? ReadWorkspaceTodo(string dir)
    {
        string content;
        try { content = File.ReadAllText(Paths.Append(dir, "notes", "TODO.md")); }
        catch { return null; }
        var parsed = ControlProtocolParser.ParseTodoLines(content);
        return parsed.Count == 0 ? null : parsed;
    }

    public Task<List<TaskTodoItem>?> ReadWorkspaceTodoAsync(string dir)
        => Exclusive(() => Task.FromResult(ReadWorkspaceTodo(dir)));

    public FileCardItem? CopyAttachment(string sourceURL, string dir)
    {
        var attachmentsDir = Paths.Append(dir, "attachments");
        try { Directory.CreateDirectory(attachmentsDir); } catch { }

        var targetName = Paths.FileName(sourceURL);
        var destURL = Paths.Append(attachmentsDir, targetName);
        var suffix = 2;
        while (File.Exists(destURL) || Directory.Exists(destURL))
        {
            var baseName = Paths.FileName(Paths.WithoutExtension(sourceURL));
            var extension = Paths.Extension(sourceURL);
            targetName = extension.Length == 0 ? $"{baseName}-{suffix}" : $"{baseName}-{suffix}.{extension}";
            destURL = Paths.Append(attachmentsDir, targetName);
            suffix++;
        }

        try
        {
            File.Copy(sourceURL, destURL, overwrite: false);
            var size = Paths.FileSize(destURL) ?? 0;
            return new FileCardItem
            {
                FileName = targetName,
                RelativePath = "attachments/" + targetName,
                SizeBytes = size
            };
        }
        catch
        {
            return null;
        }
    }

    public Task<FileCardItem?> CopyAttachmentAsync(string sourceURL, string dir)
        => Exclusive(() => Task.FromResult(CopyAttachment(sourceURL, dir)));

    public ValueMap<string, DateTimeOffset> SnapshotFileModificationDates(string dir)
    {
        var map = new ValueMap<string, DateTimeOffset>();
        var ignoredNames = new HashSet<string>(StringComparer.Ordinal) { "AGENTS.md", "GEMINI.md", "CLAUDE.md" };
        foreach (var (relative, modified) in WalkRegularFiles(dir))
        {
            if (ignoredNames.Contains(relative) || relative.StartsWith('.')) continue;
            map[relative] = modified;
        }
        return map;
    }

    public Task<ValueMap<string, DateTimeOffset>> SnapshotFileModificationDatesAsync(string dir)
        => Exclusive(() => Task.FromResult(SnapshotFileModificationDates(dir)));

    public List<FileCardItem> DetectChangedFiles(string dir, IReadOnlyDictionary<string, DateTimeOffset> before)
    {
        var after = SnapshotFileModificationDates(dir);
        var changed = new List<FileCardItem>();

        foreach (var (relative, modified) in after)
        {
            if (!before.TryGetValue(relative, out var previousDate) || previousDate != modified)
            {
                var fullPath = Paths.Append(dir, relative);
                var size = Paths.FileSize(fullPath) ?? 0;
                changed.Add(new FileCardItem
                {
                    FileName = Paths.FileName(fullPath),
                    RelativePath = relative,
                    SizeBytes = size
                });
            }
        }
        changed.Sort((a, b) => string.CompareOrdinal(a.RelativePath, b.RelativePath));
        return changed;
    }

    public Task<List<FileCardItem>> DetectChangedFilesAsync(string dir, IReadOnlyDictionary<string, DateTimeOffset> before)
        => Exclusive(() => Task.FromResult(DetectChangedFiles(dir, before)));

    public List<string> ListVisibleFiles(string dir)
    {
        var root = Paths.RealPath(dir);
        var key = root;
        if (_fileInventories.TryGetValue(key, out var cached) && cached.IsCurrent())
        {
            return cached.Paths;
        }
        var fresh = new WorkspaceFileInventory(root);
        if (!fresh.IsCurrent()) fresh = new WorkspaceFileInventory(root);
        _fileInventories.Remove(key);
        const int entryBudget = 32_768;
        if (fresh.EntryCount <= entryBudget)
        {
            if (_fileInventories.Count >= 16
                || _fileInventories.Values.Sum(inventory => inventory.EntryCount) + fresh.EntryCount > entryBudget)
            {
                _fileInventories.Clear();
            }
            _fileInventories[key] = fresh;
        }
        return fresh.Paths;
    }

    public Task<List<string>> ListVisibleFilesAsync(string dir)
        => Exclusive(() => Task.FromResult(ListVisibleFiles(dir)));

    private static IEnumerable<(string Relative, DateTimeOffset Modified)> WalkRegularFiles(string directory)
    {
        // WIN: the Swift walk is a FileManager enumerator with skipsHiddenFiles over regular files;
        // dot-prefixed names and the Hidden attribute are skipped, and reparse points are not followed.
        var pending = new Stack<string>();
        pending.Push(directory);
        while (pending.Count > 0)
        {
            var current = pending.Pop();
            FileSystemInfo[] entries;
            try { entries = new DirectoryInfo(current).GetFileSystemInfos(); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { continue; }
            foreach (var entry in entries)
            {
                if (entry.Name.StartsWith('.') || (entry.Attributes & FileAttributes.Hidden) != 0) continue;
                if ((entry.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                if (entry is DirectoryInfo subdirectory)
                {
                    pending.Push(subdirectory.FullName);
                    continue;
                }
                var relative = WorkspaceManager.RelativePath(entry.FullName, directory);
                if (relative is null) continue;
                yield return (relative, new DateTimeOffset(entry.LastWriteTimeUtc));
            }
        }
    }

    /// <summary>
    /// The visible-file cache. WIN: ported from Services/WorkspaceFileInventory.swift, which is not
    /// in this worktree's file list — kept as a private nested type so the parallel owner of that
    /// file can land theirs without colliding.
    /// </summary>
    private sealed class WorkspaceFileInventory
    {
        private readonly Dictionary<string, DirectoryStamp> _directories = new(StringComparer.Ordinal);
        private readonly bool _isComplete;

        public WorkspaceFileInventory(string root)
        {
            var paths = new List<string>();
            var complete = true;
            var rootStamp = DirectoryStamp.Capture(root);
            if (rootStamp is { } stamp)
            {
                _directories[root] = stamp;
            }
            else
            {
                complete = false;
            }
            var invisible = new HashSet<string>(StringComparer.Ordinal) { "AGENTS.md", "GEMINI.md", "CLAUDE.md" };
            Enumerate(_directories, root, root, paths, invisible, ref complete);
            Paths = paths;
            paths.Sort(StringComparer.Ordinal);
            _isComplete = complete;
        }

        public List<string> Paths { get; }

        public int EntryCount => Paths.Count + _directories.Count;

        // Directory metadata changes when any child's name, existence or file type changes.
        // Validate synchronously so a handoff also sees edits made before FSEvents is delivered.
        public bool IsCurrent() => _isComplete
            && _directories.All(pair => DirectoryStamp.Capture(pair.Key) == pair.Value);

        private static void Enumerate(Dictionary<string, DirectoryStamp> directories, string root, string directory,
            List<string> paths, HashSet<string> invisible, ref bool complete)
        {
            FileSystemInfo[] entries;
            try { entries = new DirectoryInfo(directory).GetFileSystemInfos(); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                complete = false;
                return;
            }
            foreach (var entry in entries)
            {
                if (entry.Name.StartsWith('.') || (entry.Attributes & FileAttributes.Hidden) != 0) continue;
                if ((entry.Attributes & FileAttributes.ReparsePoint) != 0)
                {
                    // WIN: the macOS enumerator lists a directory symlink but does not descend into
                    // it, and lstat on the link is no longer a directory stamp — the inventory
                    // becomes incomplete the same way here.
                    complete = false;
                    continue;
                }
                if (entry is DirectoryInfo subdirectory)
                {
                    var stamp = DirectoryStamp.Capture(subdirectory.FullName);
                    if (stamp is { } captured)
                    {
                        directories[subdirectory.FullName] = captured;
                    }
                    else
                    {
                        complete = false;
                    }
                    Enumerate(directories, root, subdirectory.FullName, paths, invisible, ref complete);
                    continue;
                }
                var relative = WorkspaceManager.RelativePath(entry.FullName, root);
                if (relative is null || invisible.Contains(relative) || relative.StartsWith('.')) continue;
                paths.Add(relative);
            }
        }
    }

    private void EnsureSymlink(string linkURL, string destination)
    {
        string? target;
        try { target = LinkTargetOf(linkURL); }
        catch { target = null; }
        if (target is not null)
        {
            var existing = Path.GetFullPath(Path.IsPathRooted(target)
                ? target
                : Path.Combine(Paths.Parent(linkURL), target));
            var destinationStandard = Path.GetFullPath(destination);
            if (existing == destinationStandard) return;
            var legacyRoot = Paths.Append(Paths.Home, "GlassCrew") + Path.DirectorySeparatorChar;
            var newRoot = _rootURL + Path.DirectorySeparatorChar;
            if (!(existing.HasPrefix(legacyRoot) && existing[legacyRoot.Length..] == destination[newRoot.Length..])) return;
            try { RemoveAny(linkURL); }
            catch { return; }
        }
        else if (File.Exists(linkURL) || Directory.Exists(linkURL))
        {
            // A real file or directory (not a link) is never touched.
            return;
        }
        try { CreateLink(linkURL, destination); } catch { }
    }

    /// <summary>
    /// WIN: `createSymbolicLink` needs a privilege (admin or Developer Mode). The symlink is the
    /// exact macOS shape and is tried first; a directory target falls back to a junction
    /// (<c>mklink /J</c>, no privilege) and a file target to a hard link, then to a plain copy.
    /// </summary>
    private static void CreateLink(string linkURL, string destination)
    {
        var targetIsDirectory = Directory.Exists(destination);
        try
        {
            if (targetIsDirectory) Directory.CreateSymbolicLink(linkURL, destination);
            else File.CreateSymbolicLink(linkURL, destination);
            return;
        }
        catch (UnauthorizedAccessException)
        {
        }
        catch (IOException)
        {
            return;
        }
        if (targetIsDirectory)
        {
            Subprocess.Run("cmd.exe", ["/d", "/c", "mklink", "/J", linkURL, destination], static _ => { },
                timeout: TimeSpan.FromSeconds(15)).GetAwaiter().GetResult();
        }
        else if (Subprocess.Run("cmd.exe", ["/d", "/c", "mklink", "/H", linkURL, destination], static _ => { },
                timeout: TimeSpan.FromSeconds(15)).GetAwaiter().GetResult().Status == 0)
        {
        }
        else
        {
            WriteAtomically(linkURL, File.ReadAllText(destination));
        }
    }

    /// WIN: `destinationOfSymbolicLink(atPath:)` — junctions and symlinks expose a LinkTarget; real
    /// files and directories report null.
    private static string? LinkTargetOf(string path)
    {
        var target = Directory.Exists(path)
            ? new DirectoryInfo(path).LinkTarget
            : new FileInfo(path).LinkTarget;
        if (target is null) return null;
        // Junctions store their target behind the `\??\` device namespace prefix.
        return target.HasPrefix(@"\\??\") ? target[5..] : target;
    }

    private static void RemoveAny(string path)
    {
        // `removeItem` deletes the link itself; a real directory goes away recursively.
        var info = Directory.Exists(path) ? new DirectoryInfo(path) : (FileSystemInfo)new FileInfo(path);
        if (info is DirectoryInfo directory)
        {
            if ((directory.Attributes & FileAttributes.ReparsePoint) != 0) directory.Delete();
            else directory.Delete(recursive: true);
        }
        else
        {
            File.Delete(path);
        }
    }

    /// WIN: `write(to:atomically:true)` — write a sibling temp file, then rename over the target.
    private static void WriteAtomically(string path, string content)
    {
        var temporary = path + ".tmp-" + Guid.NewGuid().ToString("N")[..8];
        File.WriteAllText(temporary, content, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
        File.Move(temporary, path, overwrite: true);
    }

    // MARK: - Directory stamps (the lstat(dev, inode, mtime, ctime) equivalents)

    [StructLayout(LayoutKind.Sequential)]
    private struct FileBasicInfo
    {
        public long CreationTime;
        public long LastAccessTime;
        public long LastWriteTime;
        public long ChangeTime;
        public uint FileAttributes;
    }

    private readonly record struct DirectoryStamp(long CreationTime, long LastWriteTime, long ChangeTime)
    {
        /// <summary>
        /// WIN: Swift stamps a directory with lstat's device, inode, modification and change times.
        /// Windows has no stat(2); the change time (read through GetFileInformationByHandleEx, which
        /// File.SetLastWriteTime cannot forge) plus creation and write times is the closest
        /// equivalent and still moves whenever a child entry changes.
        /// </summary>
        public static DirectoryStamp? Capture(string path)
        {
            var handle = CreateFileW(path, 0, FileShareRead | FileShareWrite | FileShareDelete,
                IntPtr.Zero, OpenExisting, FileFlagBackupSemantics, IntPtr.Zero);
            if (handle.ToInt64() == -1) return null;
            try
            {
                if (!GetFileInformationByHandleEx(handle, FileBasicInfoClass, out var info,
                    (uint)Marshal.SizeOf<FileBasicInfo>()))
                {
                    return null;
                }
                return new DirectoryStamp(info.CreationTime, info.LastWriteTime, info.ChangeTime);
            }
            finally
            {
                CloseHandle(handle);
            }
        }
    }

    private const uint FileShareRead = 0x1;
    private const uint FileShareWrite = 0x2;
    private const uint FileShareDelete = 0x4;
    private const uint OpenExisting = 3;
    private const uint FileFlagBackupSemantics = 0x02000000;
    private const int FileBasicInfoClass = 0;

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateFileW(string name, uint desiredAccess, uint shareMode, IntPtr securityAttributes,
        uint creationDisposition, uint flagsAndAttributes, IntPtr templateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandleEx(IntPtr file, int informationClass,
        out FileBasicInfo information, uint size);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);
}
