namespace CrackCrew.Core;

/// <summary>
/// Resolves the user environment, proxy settings, and native CLI binary paths while deliberately
/// preserving default CLI home/session directories so usage monitors see every spawned CLI natively.
/// Thread-safe and warmed up off the main actor at app launch.
///
/// On Windows the "login shell" step has a different failure it guards against: a GUI app inherits
/// Explorer's environment block, which does not contain PATH changes or API keys that tools added to
/// the registry after sign-in. The persisted user and machine environments are therefore merged in
/// through the same allow-list the macOS build applies to the login-shell probe.
/// </summary>
public sealed class EnvironmentResolver
{
    public static readonly EnvironmentResolver Shared = new();

    private readonly object _gate = new();
    private Dictionary<string, string>? _cached;
    private readonly SemaphoreSlim _probe = new(1, 1);

    private EnvironmentResolver() { }

    /// Warms up the environment cache off the main actor at app launch.
    public void WarmUpAsync()
    {
        _ = Task.Run(() => ResolvedEnvironment());
    }

    /// Cold callers share a single bounded probe.
    public Dictionary<string, string> ResolvedEnvironment()
    {
        lock (_gate)
        {
            if (_cached is not null) return _cached;
        }
        _probe.Wait();
        try
        {
            lock (_gate)
            {
                if (_cached is not null) return _cached;
                var computed = BuildEnvironment();
                _cached = computed;
                return computed;
            }
        }
        finally
        {
            _probe.Release();
        }
    }

    public static Dictionary<string, string> BuildEnvironment(IReadOnlyDictionary<string, string>? launchEnvironment = null)
    {
        var env = new Dictionary<string, string>(
            launchEnvironment ?? CurrentEnvironment(), StringComparer.OrdinalIgnoreCase);
        // Never inherit the launcher's working-directory or git-repo variables across into a child CLI.
        foreach (var key in new[]
                 {
                     "PWD", "OLDPWD", "INIT_CWD", "CDPATH", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX"
                 })
        {
            env.Remove(key);
        }
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        env["HOME"] = home;

        // 1. Persisted user & machine environment (proxy vars, custom PATH, CLI keys).
        var persisted = CapturePersistedEnvironment();
        var allowedPrefixes = new[] { "OPENAI_", "DEEPSEEK_", "ANTHROPIC_", "GEMINI_", "GOOGLE_", "CODEX_", "OPENCODE_", "AGY_", "XDG_" };
        var allowedExact = new HashSet<string>(StringComparer.Ordinal)
        {
            "PATH", "LANG", "LC_ALL", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS", "REQUESTS_CA_BUNDLE", "NO_PROXY",
            "no_proxy", "CRACKCREW_OPENCODE_PLUGINS"
        };
        foreach (var (key, value) in persisted)
        {
            var upper = key.ToUpperInvariant();
            if (allowedExact.Contains(key) || upper.Contains("PROXY") || upper.EndsWith("_API_KEY", StringComparison.Ordinal)
                || allowedPrefixes.Any(prefix => upper.StartsWith(prefix, StringComparison.Ordinal)))
            {
                // The live process wins over the registry for everything but PATH, which is merged below.
                if (!env.ContainsKey(key)) env[key] = value;
            }
        }

        // 2. Standard CLI install locations are always on PATH (npm shims, OpenCode's installer, WinGet).
        var appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var requiredPaths = new[]
        {
            Path.Combine(appData, "npm"),
            Path.Combine(home, ".opencode", "bin"),
            Path.Combine(home, ".local", "bin"),
            Path.Combine(localAppData, "Microsoft", "WinGet", "Links")
        };
        var segments = new List<string>(requiredPaths);
        var existingPath = env.GetValueOrDefault("PATH") ?? "";
        foreach (var source in new[] { existingPath }.Concat(persisted.Where(pair => pair.Key.Equals("PATH", StringComparison.OrdinalIgnoreCase)).Select(pair => pair.Value)))
        {
            foreach (var segment in source.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
            {
                var cleaned = segment.Trim().Trim('"');
                if (cleaned.Length > 0 && !segments.Any(existing => existing.Equals(cleaned, StringComparison.OrdinalIgnoreCase)))
                {
                    segments.Add(cleaned);
                }
            }
        }
        env["PATH"] = string.Join(Path.PathSeparator, segments);

        // 3. Fallback to system proxy settings if the environment did not export any.
        if (!env.ContainsKey("HTTP_PROXY") && !env.ContainsKey("http_proxy") && !env.ContainsKey("ALL_PROXY")
            && !env.ContainsKey("all_proxy") && !env.ContainsKey("HTTPS_PROXY") && !env.ContainsKey("https_proxy"))
        {
            if (SystemProxy.Query() is { } proxy)
            {
                if (proxy.HttpHost is { } httpHost)
                {
                    env["HTTP_PROXY"] = env["http_proxy"] = $"http://{httpHost}:{proxy.HttpPort}";
                }
                if (proxy.HttpsHost is { } httpsHost)
                {
                    env["HTTPS_PROXY"] = env["https_proxy"] = $"http://{httpsHost}:{proxy.HttpsPort}";
                }
                if (proxy.SocksHost is { } socksHost)
                {
                    env["ALL_PROXY"] = env["all_proxy"] = $"socks5://{socksHost}:{proxy.SocksPort}";
                }
            }
        }

        // 4. Clean output for pipe consumers.
        env["NO_COLOR"] = "1";
        env["TERM"] = "dumb";

        return Subprocess.RemovingHostAgentEnvironment(env);
    }

    /// <summary>
    /// Returns the CLI's executable for a driver, or null when it is not installed.
    /// `overridePath` is honoured first; otherwise PATH is searched, then well-known install locations.
    /// </summary>
    public string? ResolveBinary(DriverType driver, string overridePath)
    {
        var trimmed = overridePath.Trim();
        if (trimmed.Length > 0)
        {
            var expanded = ExpandHome(trimmed);
            if (Subprocess.SearchPath(expanded) is { } overrideResolved) return overrideResolved;
        }

        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string name;
        string[] fallbacks;
        switch (driver)
        {
            case DriverType.AgyCLI:
                name = "agy";
                fallbacks =
                [
                    Path.Combine(home, ".local", "bin", "agy.exe"),
                    Path.Combine(appData, "npm", "agy.cmd")
                ];
                break;
            case DriverType.CodexCLI:
                name = "codex";
                fallbacks =
                [
                    Path.Combine(home, ".local", "bin", "codex.exe"),
                    Path.Combine(appData, "npm", "codex.cmd")
                ];
                break;
            case DriverType.OpencodeCLI:
                name = "opencode";
                fallbacks =
                [
                    Path.Combine(home, ".opencode", "bin", "opencode.exe"),
                    Path.Combine(home, ".local", "bin", "opencode.exe"),
                    Path.Combine(appData, "npm", "opencode.cmd")
                ];
                break;
            default:
                return null;
        }

        var path = ResolvedEnvironment().GetValueOrDefault("PATH") ?? "";
        foreach (var directory in path.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            if (Subprocess.SearchPath(Path.Combine(directory.Trim('"'), name)) is { } onPath) return onPath;
        }
        return fallbacks.FirstOrDefault(File.Exists);
    }

    /// <summary>
    /// Reads the persisted environment (the registry-backed user and machine variables) — the
    /// Windows counterpart of probing the login shell.
    /// </summary>
    public static Dictionary<string, string> CapturePersistedEnvironment()
    {
        var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var target in new[] { EnvironmentVariableTarget.Machine, EnvironmentVariableTarget.User })
        {
            try
            {
                var variables = Environment.GetEnvironmentVariables(target);
                foreach (var key in variables.Keys)
                {
                    // Machine PATH comes first so the user can override by listing a directory earlier;
                    // for every other variable the user scope wins.
                    if (key is string name && name.Length > 0 && name[0] != '='
                        && (target == EnvironmentVariableTarget.User || !result.ContainsKey(name)))
                    {
                        result[name] = variables[key] as string ?? "";
                    }
                }
            }
            catch (Exception error) when (error is System.Security.SecurityException or IOException or UnauthorizedAccessException)
            {
            }
        }
        return result;
    }

    private static Dictionary<string, string> CurrentEnvironment()
    {
        var variables = Environment.GetEnvironmentVariables();
        var result = new Dictionary<string, string>(variables.Count, StringComparer.OrdinalIgnoreCase);
        foreach (var key in variables.Keys)
        {
            if (key is string name && name.Length > 0 && name[0] != '=') result[name] = variables[key] as string ?? "";
        }
        return result;
    }

    private static string ExpandHome(string path)
    {
        if (path == "~") return Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (path.StartsWith("~\\") || path.StartsWith("~/"))
        {
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), path[2..]);
        }
        return Environment.ExpandEnvironmentVariables(path);
    }
}
