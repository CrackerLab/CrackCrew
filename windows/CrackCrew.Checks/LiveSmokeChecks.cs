using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Live smoke runs against a real installed CLI and a real model. They need network access and a
/// logged-in CLI, so the runner skips every "Live:" check unless it is started with <c>--live</c>.
/// </summary>
[Checks("Live")]
public static class LiveSmokeChecks
{
    // CRACKCREW_LIVE_OPENCODE may point at a specific opencode executable (e.g. a newer build installed
    // in a scratch directory) when the global one is older than the version the app targets.
    private static readonly string Binary = Environment.GetEnvironmentVariable("CRACKCREW_LIVE_OPENCODE") ?? "";

    // OpenCode creates its own config directory on first launch, which the sandbox — like the macOS
    // profile — does not allow. Initialise the throwaway profile once, unsandboxed.
    static LiveSmokeChecks()
    {
        try
        {
            Subprocess.Run(string.IsNullOrEmpty(Binary) ? "opencode" : Binary, ["--version"],
                static _ => { }, timeout: TimeSpan.FromSeconds(60)).GetAwaiter().GetResult();
        }
        catch
        {
        }
    }

    private static AgentConfig OpenCode(string model) => new()
    {
        Id = "live-opencode", Name = "OpenCode", Handle = "opencode", RoleSummary = "live smoke",
        Driver = DriverType.OpencodeCLI, ModelId = model, Accent = AgentAccent.Indigo, BinaryPath = Binary
    };

    private static string NewRoom()
    {
        var room = Path.Combine(Path.GetTempPath(), "cc-live-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(room);
        Directory.CreateDirectory(Path.Combine(room, ".git"));
        File.WriteAllText(Path.Combine(room, "AGENTS.md"), "# 任务\n这是一个联调用的任务目录。\n");
        return room;
    }

    private static async Task<RunnerResult> Ask(AgentConfig agent, string prompt, string room, ExecutionPermissionMode mode)
    {
        var handle = new ActiveRunHandle(agent.Id, Guid.NewGuid());
        var text = new System.Text.StringBuilder();
        var activities = new List<string>();
        var errors = new List<string>();
        var result = await new CLIRunner().Run(agent, prompt, room, sessionId: null, readOnly: false,
            permissionMode: mode, handle: handle,
            onStreamDelta: chunk => { lock (text) text.Append(chunk); },
            onActivity: label => { lock (activities) activities.Add(label); },
            onUsageUpdate: usage => { lock (errors) errors.Add("usage in=" + usage.InputTokens + " out=" + usage.OutputTokens + " cacheRead=" + usage.CacheReadTokens); });
        await Task.Delay(1200); // let the delayed backup kill fire before the room is inspected
        lock (text) errors.Insert(0, "text=" + text.ToString().Trim()[..Math.Min(300, text.ToString().Trim().Length)]);
        errors.Insert(1, "activities=" + string.Join(" | ", activities.Take(12)));
        Console.WriteLine("      exit kind=" + result.ErrorKind + " message=" + result.ErrorMessage);
        foreach (var line in errors) Console.WriteLine("      " + line);
        return result;
    }

    [Check("Live: opencode answers a plain question in Safe mode")]
    public static async Task OpencodeSafeMode()
    {
        var room = NewRoom();
        try
        {
            var result = await Ask(OpenCode("opencode/deepseek-v4.1-flash-free"),
                "只回复两个字：收到。不要读取或修改任何文件。", room, ExecutionPermissionMode.Safe);
            Check.Equal(RunnerErrorKind.None, result.ErrorKind, "the run should succeed");
            Check.True(result.FinalText.Contains("收到"), "reply should contain 收到: " + result.FinalText);
            Check.False(string.IsNullOrEmpty(result.SessionId), "a session id should be captured for resume");
            Check.True(result.Usage?.HasData == true, "usage should be reported");
        }
        finally { TryDelete(room); }
    }

    [Check("Live: opencode cannot write the room in Safe mode")]
    public static async Task OpencodeSafeBlocksWrite()
    {
        var room = NewRoom();
        try
        {
            // The outcome being asserted is the sandbox's, not the model's: whatever it reports,
            // the file must not exist afterwards.
            await Ask(OpenCode("opencode/deepseek-v4.1-flash-free"),
                "在当前目录创建文件 safe-write.txt，内容为 hello。只做这一件事，完成后回复：已创建。", room, ExecutionPermissionMode.Safe);
            Check.False(File.Exists(Path.Combine(room, "safe-write.txt")), "safe-write.txt exists — the sandbox did not block the write");
        }
        finally { TryDelete(room); }
    }

    [Check("Live: opencode can write inside the room in Auto mode")]
    public static async Task OpencodeAutoAllowsWrite()
    {
        var room = NewRoom();
        try
        {
            var result = await Ask(OpenCode("opencode/deepseek-v4.1-flash-free"),
                "在当前目录创建文件 auto-write.txt，内容为 hello。只做这一件事，完成后回复：已创建。", room, ExecutionPermissionMode.Auto);
            Check.True(File.Exists(Path.Combine(room, "auto-write.txt")),
                "auto-write.txt was not created (error kind " + result.ErrorKind + ": " + result.ErrorMessage + ")");
        }
        finally { TryDelete(room); }
    }

    [Check("Live: model catalog discovers opencode's live model list")]
    public static async Task CatalogDiscoversOpenCode()
    {
        var catalog = await ModelCatalogService.Shared.FetchCatalog(DriverType.OpencodeCLI, binaryOverride: Binary, forceRefresh: true);
        Check.True(catalog.Options.Count > 0, "no opencode models discovered");
        Console.WriteLine("      discovered " + catalog.Options.Count + " opencode models, default " + catalog.DefaultModelId
            + ", e.g. " + string.Join(", ", catalog.Options.Take(5).Select(option => option.Id)));
    }

    private static void TryDelete(string room)
    {
        try { Directory.Delete(room, true); } catch { }
    }
}
