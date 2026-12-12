using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace CrackCrew.Core;

/// <summary>
/// Windows replacement for the macOS seatbelt profile in WorkspaceSandbox.swift.
///
/// The macOS profile is `(allow default) (deny file-write*)` plus write allowances for an explicit
/// list of paths. Windows has no seatbelt, and the obvious native equivalent — a write-restricted
/// token — turned out not to be enforced for file writes when measured on Windows 11 (26200): a
/// child holding such a token wrote everywhere regardless of its ACL entries. What is enforced is
/// Windows Integrity Control, the mechanism browser sandboxes use:
///
/// 1. <b>Low integrity token</b> — the child runs with a token derived from this process's own
///    token, lowered to Low integrity and stripped of every privilege but traverse. A Low integrity
///    process cannot write to any object that is not itself labelled Low: not the user's files, not
///    the registry. Reads and network access are unrestricted. That is `(deny file-write*)`.
/// 2. <b>Low labels</b> — the writable paths (scratch temp, the room in Auto mode, OpenCode's own
///    state directories) get an inheritable Low label. Those are the `(allow file-write*)` lines.
///    The room's <c>.git</c> keeps a Medium label so checkpoints cannot be rewritten from inside.
/// 3. In Safe mode the room is (re)labelled Medium, which takes the write allowance away again.
///
/// Two properties of the macOS profile do not carry over and are stated here rather than hidden:
/// labels are not scoped to one process — <i>any</i> Low integrity process on the machine can write
/// a Low-labelled directory — and the allowance for OpenCode's state therefore applies to that
/// program's whole data directory. Like the seatbelt profile this is a guardrail against a runaway
/// CLI, not a security boundary against hostile code.
/// </summary>
public static class WorkspaceSandbox
{
    private static readonly object Gate = new();
    /// The label most recently applied to each directory in this process. A directory switches
    /// between Low and Medium whenever the permission mode changes, so this is "last label per
    /// directory", not a set of applied labels.
    private static readonly Dictionary<string, string> Applied = new(StringComparer.OrdinalIgnoreCase);

    // Integrity labels: "no write up" at the given level, inherited by everything below.
    private const string LowLabel = "S:(ML;OICI;NW;;;LW)";
    private const string MediumLabel = "S:(ML;OICI;NW;;;ME)";
    private const string LowIntegritySid = "S-1-16-4096";

    private static bool? _available;

    /// Seatbelt needs `/usr/bin/sandbox-exec`; here it needs a token that can be derived and lowered.
    /// Probed once, remembered.
    public static bool IsAvailable
    {
        get
        {
            lock (Gate)
            {
                _available ??= Probe();
                return _available.Value;
            }
        }
    }

    /// Scratch directory every sandboxed child may write to (the temp-directory allowance on macOS).
    public static string ScratchDirectory => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "CrackCrew", "SandboxTemp");

    /// <summary>
    /// Builds the sandbox plan for a launch (`profile(mode:directory:driver:environment:)`). Returns
    /// null when the sandbox is unavailable on this machine.
    /// </summary>
    public static SandboxPlan? Plan(
        ExecutionPermissionMode mode, string directory, DriverType driver, IReadOnlyDictionary<string, string> environment)
    {
        if (!IsAvailable) return null;
        var room = Subprocess.Canonical(directory);
        var writable = new List<string> { ScratchDirectory };
        if (driver == DriverType.OpencodeCLI) writable.AddRange(OpenCodeDataDirectories(room, environment));
        if (mode == ExecutionPermissionMode.Auto) writable.Add(room);

        var rules = new List<string>
        {
            "(version 1)", "(allow default)", "(deny file-write*)", "(allow file-write* (literal \"/dev/null\"))"
        };
        rules.AddRange(writable.Select(path => $"(allow file-write* (subpath \"{path}\"))"));
        rules.Add(mode == ExecutionPermissionMode.Safe
            ? $"(deny file-write* (subpath \"{room}\"))"
            : $"(deny file-write* (subpath \"{Path.Combine(room, ".git")}\"))");

        return new SandboxPlan
        {
            Directory = room,
            Mode = mode,
            Driver = driver,
            Environment = environment,
            Profile = string.Join("\n", rules)
        };
    }

    /// Makes the plan true on disk and points the child's temp directory at the scratch space.
    internal static void Apply(SandboxPlan plan, Dictionary<string, string> environment)
    {
        lock (Gate)
        {
            var scratch = ScratchDirectory;
            Directory.CreateDirectory(scratch);
            SetLabel(scratch, LowLabel);
            environment["TEMP"] = scratch;
            environment["TMP"] = scratch;

            SetLabel(plan.Directory, plan.Mode == ExecutionPermissionMode.Auto ? LowLabel : MediumLabel);

            var gitDirectory = Path.Combine(plan.Directory, ".git");
            // Integrity labels are per-launch and cannot be set on a path that does not exist yet
            // (the macOS seatbelt profile denies `.git` by path regardless). The checkpoint engine
            // creates the repo between launches, so it is protected from the next launch on; a CLI
            // that runs `git init` itself mid-session stays Low until then. A guardrail, not a
            // boundary — same as on macOS.
            if (Directory.Exists(gitDirectory)) SetLabel(gitDirectory, MediumLabel);

            if (plan.Driver == DriverType.OpencodeCLI)
            {
                foreach (var path in OpenCodeDataDirectories(plan.Directory, plan.Environment))
                {
                    Directory.CreateDirectory(path);
                    SetLabel(path, LowLabel);
                }
            }
        }
    }

    /// <summary>
    /// Derives the sandbox token from this process's own token: a copy with every privilege but
    /// traverse dropped, lowered to Low integrity. Being a derived copy of the caller's token, it
    /// needs no assignment privilege, so this works unelevated.
    /// </summary>
    internal static SafeAccessTokenHandle CreateSandboxToken()
    {
        if (!Native.OpenProcessToken(Process.GetCurrentProcess().SafeHandle, Native.TokenSandboxAccess, out var primary))
        {
            throw SandboxFailure("无法读取当前进程令牌。");
        }

        using (primary)
        {
            if (!Native.CreateRestrictedToken(primary, Native.DisabledMaxPrivilege,
                    0, IntPtr.Zero, 0, IntPtr.Zero, 0, IntPtr.Zero, out var token))
            {
                throw SandboxFailure("无法创建沙盒令牌。");
            }

            try
            {
                LowerToIntegrity(token);
                return token;
            }
            catch
            {
                token.Dispose();
                throw;
            }
        }
    }

    private static void LowerToIntegrity(SafeAccessTokenHandle token)
    {
        if (!Native.ConvertStringSidToSidW(LowIntegritySid, out var sid)) throw SandboxFailure("无法解析完整性级别。");
        try
        {
            var size = Marshal.SizeOf<Native.TokenMandatoryLabel>() + (int)Native.GetLengthSid(sid);
            var buffer = Marshal.AllocHGlobal(size);
            try
            {
                Marshal.StructureToPtr(new Native.TokenMandatoryLabel { Label = sid, Attributes = 0 }, buffer, false);
                if (!Native.SetTokenInformationBuffer(token, Native.TokenIntegrityLevel, buffer, size))
                {
                    throw SandboxFailure("无法设置沙盒完整性级别。");
                }
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
        }
        finally
        {
            // ConvertStringSidToSidW is documented to require LocalFree (FreeSid is for
            // AllocateAndInitializeSid).
            Native.LocalFree(sid);
        }
    }

    // MARK: - Integrity labels

    private static void SetLabel(string path, string label)
    {
        if (!Directory.Exists(path)) return;
        // Re-applying the label a directory already carries would walk the whole tree for nothing.
        if (Applied.TryGetValue(path, out var current) && current == label) return;

        if (!Native.ConvertStringSecurityDescriptorToSecurityDescriptorW(label, Native.SecurityDescriptorRevision, out var descriptor, out _))
        {
            throw SandboxFailure("无法生成完整性标签。");
        }

        try
        {
            if (!Native.GetSecurityDescriptorSacl(descriptor, out _, out var sacl, out _))
            {
                throw SandboxFailure("无法读取完整性标签。");
            }
            var error = Native.SetNamedSecurityInfoW(path, Native.SeFileObject, Native.LabelSecurityInformation,
                IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, sacl);
            if (error != 0)
            {
                // Labelled storage is NTFS / ReFS only; a room on another file system cannot be sandboxed.
                throw new SubprocessException(
                    $"无法给任务目录设置沙盒标签：{new Win32Exception((int)error).Message}（需要 NTFS 或 ReFS 卷）", (int)error);
            }
            Applied[path] = label;
        }
        finally
        {
            Native.LocalFree(descriptor);
        }
    }

    private static bool Probe()
    {
        if (!OperatingSystem.IsWindows()) return false;
        try
        {
            using var token = CreateSandboxToken();
            return !token.IsInvalid && !token.IsClosed;
        }
        catch
        {
            return false;
        }
    }

    // MARK: - Helpers

    /// <summary>
    /// OpenCode's own state, data and cache directories (XDG on macOS). The same precedence is kept;
    /// Windows may also host them under AppData, so those locations are granted when they exist.
    /// </summary>
    private static IEnumerable<string> OpenCodeDataDirectories(string room, IReadOnlyDictionary<string, string> environment)
    {
        string Resolve(string variable, string fallback)
        {
            if (environment.TryGetValue(variable, out var configured) && Path.IsPathRooted(configured)) return configured;
            var home = environment.TryGetValue("USERPROFILE", out var profile) && Path.IsPathRooted(profile)
                ? profile
                : Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            return Path.Combine(home, fallback);
        }

        var roots = new List<string>
        {
            Path.Combine(Resolve("XDG_DATA_HOME", ".local" + Path.DirectorySeparatorChar + "share"), "opencode"),
            Path.Combine(Resolve("XDG_STATE_HOME", ".local" + Path.DirectorySeparatorChar + "state"), "opencode"),
            Path.Combine(Resolve("XDG_CACHE_HOME", ".cache"), "opencode")
        };
        foreach (var variable in new[] { "LOCALAPPDATA", "APPDATA" })
        {
            if (environment.TryGetValue(variable, out var root) && Path.IsPathRooted(root))
            {
                roots.Add(Path.Combine(root, "opencode"));
            }
        }

        var roomPrefix = room.TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
        var index = 0;
        foreach (var root in roots)
        {
            var standard = index++ < 3;
            string path;
            try
            {
                path = Subprocess.Canonical(root);
            }
            catch (Exception error) when (error is ArgumentException or PathTooLongException or NotSupportedException)
            {
                continue;
            }
            // Never label a path that contains (or lies inside) the room: the room has its own rule.
            if (path.Equals(room, StringComparison.OrdinalIgnoreCase)) continue;
            if (path.StartsWith(roomPrefix, StringComparison.OrdinalIgnoreCase)) continue;
            if (room.StartsWith(path.TrimEnd('\\', '/') + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) continue;
            // The three XDG directories are OpenCode's own whatever their state: on a fresh profile they
            // do not exist yet and the sandboxed child cannot create them, so Apply makes them first.
            // The AppData locations are granted only when something already lives there.
            if (Directory.Exists(path) || standard) yield return path;
        }
    }

    private static SubprocessException SandboxFailure(string message) => new(message, Marshal.GetLastWin32Error());
}
