using System.Text.Json;

namespace CrackCrew.Core;

/// <summary>One selectable model row of a driver catalog (Swift `ModelOption` struct).</summary>
public sealed record ModelOption(string Id, string DisplayName, string? Group = null, ValueList<string>? SupportedEfforts = null);

/// <summary>Per-driver snapshot (Swift `DriverModelCatalog` struct).</summary>
internal sealed record DriverModelCatalog
{
    public ValueList<ModelOption> Options { get; set; } = [];
    public string? DefaultModelId { get; set; }
    public string? DefaultReasoningEffort { get; set; }
    public DateTimeOffset? LastUpdated { get; set; }
    public bool IsLoading { get; set; }
}

/// <summary>
/// Discovers real available models & default configurations from local CLIs
/// (`agy models`, `~/.codex/models_cache.json` + `~/.codex/config.toml`, `opencode models`)
/// completely asynchronously off MainActor.
/// </summary>
public sealed class ModelCatalogService
{
    public static readonly ModelCatalogService Shared = new();

    private readonly object _gate = new();
    private readonly Dictionary<DriverType, DriverModelCatalog> _cache = [];

    private ModelCatalogService() { }

    internal DriverModelCatalog CachedCatalog(DriverType driver)
    {
        lock (_gate)
        {
            return _cache.GetValueOrDefault(driver) ?? new DriverModelCatalog();
        }
    }

    internal async Task<DriverModelCatalog> FetchCatalog(
        DriverType driver,
        string binaryOverride = "",
        bool forceRefresh = false)
    {
        if (!forceRefresh)
        {
            var existing = CachedCatalog(driver);
            if (existing.Options.Count > 0
                && existing.LastUpdated is { } updated
                && Dates.Since(Dates.Now, updated) < 300)
            {
                return existing;
            }
        }

        var catalog = await Task.Run(() =>
        {
            DriverModelCatalog result;
            switch (driver)
            {
                case DriverType.AgyCLI:
                    result = DiscoverAgyModels(binaryOverride);
                    break;
                case DriverType.CodexCLI:
                    result = DiscoverCodexModels();
                    break;
                case DriverType.OpencodeCLI:
                    result = DiscoverOpenCodeModels(binaryOverride);
                    break;
                case DriverType.OpenAIAPI:
                    result = new DriverModelCatalog
                    {
                        Options =
                        [
                            new ModelOption("deepseek-chat", "DeepSeek Chat", "DeepSeek"),
                            new ModelOption("deepseek-reasoner", "DeepSeek Reasoner", "DeepSeek"),
                            new ModelOption("MiniMax-M4", "MiniMax M4", "MiniMax"),
                            new ModelOption("gpt-4o", "GPT-4o", "OpenAI")
                        ],
                        DefaultModelId = null,
                        LastUpdated = Dates.Now,
                        IsLoading = false
                    };
                    break;
                default:
                    result = new DriverModelCatalog { Options = [], DefaultModelId = null, LastUpdated = Dates.Now, IsLoading = false };
                    break;
            }

            lock (_gate) { _cache[driver] = result; }
            return result;
        }).ConfigureAwait(false);
        return catalog;
    }

    /// <summary>Formats a raw model ID into a concise, readable label for menus &amp; badges.</summary>
    public string FriendlyLabel(string rawId, DriverType? driver = null)
    {
        var trimmed = rawId.Trim();
        if (trimmed.Length == 0) return "CLI 默认";

        if (driver is { } driverValue)
        {
            var catalog = CachedCatalog(driverValue);
            if (catalog.Options.FirstOrDefault(option => option.Id == trimmed) is { } match)
            {
                return match.DisplayName;
            }
        }
        else
        {
            List<DriverModelCatalog> allCatalogs;
            lock (_gate) { allCatalogs = _cache.Values.ToList(); }
            foreach (var catalog in allCatalogs)
            {
                if (catalog.Options.FirstOrDefault(option => option.Id == trimmed) is { } match)
                {
                    return match.DisplayName;
                }
            }
        }

        // Clean fallback formatting for slugs like "deepseek/deepseek-v4-pro" or "gpt-6.2-sol"
        var slashIdx = trimmed.LastIndexOf('/');
        if (slashIdx >= 0)
        {
            return trimmed[(slashIdx + 1)..];
        }
        return trimmed;
    }

    /// <summary>
    /// Filters available model options to prevent cross-provider mismatches on multi-vendor aggregators
    /// like OpenCode or single-endpoint OpenAI-compatible APIs (while allowing full switching on agy/codex).
    /// </summary>
    internal List<ModelOption> FilteredModelOptions(AgentConfig agent, IReadOnlyList<ModelOption> allOptions, bool allowAllIfUnscoped = false)
    {
        switch (agent.Driver)
        {
            case DriverType.AgyCLI:
            case DriverType.CodexCLI:
                return allOptions.ToList();

            case DriverType.OpencodeCLI:
            {
                if (agent.IsFreeBuiltin == true)
                {
                    var explicitModel = agent.ModelId.Trim();
                    if (explicitModel.Length > 0)
                    {
                        var label = FriendlyLabel(explicitModel, DriverType.OpencodeCLI);
                        return [new ModelOption(explicitModel, label, "opencode")];
                    }
                    return [];
                }
                if (InferredOpenCodeProvider(agent) is { } lockedProvider)
                {
                    return allOptions.Where(option =>
                    {
                        var slash = option.Id.IndexOf('/');
                        var provider = (slash >= 0 ? option.Id[..slash] : option.Id).Lowercased();
                        return provider == lockedProvider;
                    }).ToList();
                }
                return allowAllIfUnscoped ? allOptions.ToList() : [];
            }

            case DriverType.OpenAIAPI:
            {
                var hint = $"{agent.ApiBaseURL} {agent.Name} {agent.Handle} {agent.ModelId}".Lowercased();
                if (hint.Contains("minimax"))
                {
                    return allOptions.Where(option => option.Id.Lowercased().Contains("minimax")).ToList();
                }
                if (hint.Contains("deepseek"))
                {
                    return allOptions.Where(option => option.Id.Lowercased().Contains("deepseek")).ToList();
                }
                if (hint.Contains("openai.com") || hint.Contains("gpt"))
                {
                    return allOptions.Where(option => option.Id.Lowercased().Contains("gpt")).ToList();
                }
                var explicitModel = agent.ModelId.Trim();
                if (explicitModel.Length > 0)
                {
                    return [new ModelOption(explicitModel, explicitModel, null)];
                }
                return allowAllIfUnscoped ? allOptions.ToList() : [];
            }

            default:
                return [];
        }
    }

    /// <summary>Infers the single authenticated provider scope for an OpenCode member (e.g. "deepseek", "minimax", "opencode").</summary>
    internal string? InferredOpenCodeProvider(AgentConfig agent)
    {
        var explicitModel = agent.ModelId.Trim().Lowercased();
        var slashIdx = explicitModel.IndexOf('/');
        if (slashIdx >= 0)
        {
            var prefix = explicitModel[..slashIdx].Trim();
            if (prefix.Length > 0) return prefix;
        }

        var identity = $"{agent.Name} {agent.Handle}".Lowercased();
        (string[] Keywords, string Provider)[] mappings =
        [
            (["deepseek"], "deepseek"),
            (["minimax"], "minimax"),
            (["claude", "anthropic"], "anthropic"),
            (["qwen", "通义", "千问", "alibaba", "dashscope"], "alibaba"),
            (["kimi", "moonshot"], "moonshot"),
            (["glm", "智谱", "zhipu"], "zhipu"),
            (["gemini", "google"], "google"),
            (["openai", "gpt"], "openai"),
            (["opencode", "free", "免费"], "opencode")
        ];
        foreach (var entry in mappings)
        {
            if (entry.Keywords.Any(identity.Contains))
            {
                return entry.Provider;
            }
        }
        return null;
    }

    /// <summary>Resolves the effective model ID that will be invoked if `agent.modelId` is empty.</summary>
    internal (string modelId, bool isInheritedDefault) EffectiveModelId(AgentConfig agent)
    {
        var explicitModel = agent.ModelId.Trim();
        if (explicitModel.Length > 0)
        {
            return (explicitModel, false);
        }
        if (agent.Driver == DriverType.OpencodeCLI)
        {
            var scoped = FilteredModelOptions(agent, CachedCatalog(DriverType.OpencodeCLI).Options);
            if (CachedCatalog(DriverType.OpencodeCLI).DefaultModelId is { } def
                && scoped.Any(option => option.Id == def))
            {
                return (def, true);
            }
            if (scoped.FirstOrDefault() is { } firstScoped)
            {
                return (firstScoped.Id, true);
            }
        }
        if (CachedCatalog(agent.Driver).DefaultModelId is { } driverDefault && driverDefault.Length > 0)
        {
            return (driverDefault, true);
        }
        if (agent.Driver == DriverType.CodexCLI && ReadCodexDefaultModelFromConfig() is { } tomlModel)
        {
            return (tomlModel, true);
        }
        return ("", true);
    }

    /// <summary>Returns the reasoning effort levels actually supported by this driver / model.</summary>
    internal List<string> SupportedReasoningEfforts(DriverType driver, string modelId)
    {
        var trimmed = modelId.Trim();
        switch (driver)
        {
            case DriverType.AgyCLI:
                return ["low", "medium", "high", "xhigh", "max"];
            case DriverType.CodexCLI:
            {
                var catalog = CachedCatalog(DriverType.CodexCLI);
                var targetId = trimmed.Length > 0 ? trimmed : (catalog.DefaultModelId ?? ReadCodexDefaultModelFromConfig() ?? "");
                if (catalog.Options.FirstOrDefault(option => option.Id == targetId) is { } option
                    && option.SupportedEfforts is { } levels && levels.Count > 0)
                {
                    return [.. levels];
                }
                return ["low", "medium", "high", "xhigh", "max", "ultra"];
            }
            case DriverType.OpencodeCLI:
                return ["low", "medium", "high", "max"];
            default:
                return [];
        }
    }

    /// <summary>Resolves the effective reasoning effort for an agent (explicit override vs CLI default / model suffix).</summary>
    internal (string level, bool isDefault) EffectiveReasoningEffort(AgentConfig agent)
    {
        var explicitLevel = (agent.ReasoningEffort ?? "").Trim();
        if (explicitLevel.Length > 0)
        {
            return (explicitLevel, false);
        }
        switch (agent.Driver)
        {
            case DriverType.AgyCLI:
            {
                var model = EffectiveModelId(agent).modelId.Lowercased();
                foreach (var suffix in new[] { "xhigh", "high", "medium", "low", "max" })
                {
                    if (model.HasSuffix("-" + suffix))
                    {
                        return (suffix, true);
                    }
                }
                return ("", true);
            }
            case DriverType.CodexCLI:
            {
                if (CachedCatalog(DriverType.CodexCLI).DefaultReasoningEffort is { } def && def.Length > 0)
                {
                    return (def, true);
                }
                if (ReadCodexDefaultReasoningEffortFromConfig() is { } tomlDef && tomlDef.Length > 0)
                {
                    return (tomlDef, true);
                }
                return ("", true);
            }
            default:
                return ("", true);
        }
    }

    public static string EffortDisplayName(string level)
    {
        switch (level.Lowercased())
        {
            case "low": return "低 · Low";
            case "medium": return "中 · Medium";
            case "high": return "高 · High";
            case "xhigh": return "超高 · XHigh";
            case "max": return "极致 · Max";
            case "ultra": return "极限 · Ultra";
            default: return level;
        }
    }

    public static string EffortShortBadge(string level)
    {
        switch (level.Lowercased())
        {
            case "low": return "Low";
            case "medium": return "Med";
            case "high": return "High";
            case "xhigh": return "XHigh";
            case "max": return "Max";
            case "ultra": return "Ultra";
            default: return level;
        }
    }

    // MARK: - 1. Antigravity CLI (`agy models`)

    private DriverModelCatalog DiscoverAgyModels(string binaryOverride)
    {
        var options = new List<ModelOption>();

        if (EnvironmentResolver.Shared.ResolveBinary(DriverType.AgyCLI, binaryOverride) is { } bin
            && RunQuickCLI(bin, ["models"], TimeSpan.FromSeconds(8.0)) is { } output)
        {
            foreach (var rawLine in output.Split('\n'))
            {
                var line = rawLine.Trim();
                if (line.Length == 0 || line.Lowercased().HasPrefix("fetching")) continue;
                var parts = line.Split('\t', 2).Select(part => part.Trim()).ToArray();
                if (parts.FirstOrDefault() is not { Length: > 0 } id || id.Contains(' ')) continue;
                var label = parts.Length > 1 && parts[1].Length > 0 ? parts[1] : id;
                string group;
                if (id.HasPrefix("gemini-4-neon"))
                {
                    group = "Gemini Neon";
                }
                else if (id.HasPrefix("gemini-4-carbon"))
                {
                    group = "Gemini Carbon";
                }
                else if (id.HasPrefix("gemini-4-hydrogen"))
                {
                    group = "Gemini Hydrogen";
                }
                else if (id.HasPrefix("claude-"))
                {
                    group = "Claude";
                }
                else
                {
                    group = "其他";
                }
                options.Add(new ModelOption(id, label, group));
            }
        }

        if (options.Count == 0)
        {
            // Instant fallback if offline or CLI timed out
            options =
            [
                new ModelOption("gemini-4-neon-high", "Gemini 4 Neon (High)", "Gemini Neon"),
                new ModelOption("gemini-4-neon-xhigh", "Gemini 4 Neon (XHigh)", "Gemini Neon"),
                new ModelOption("gemini-4-neon-medium", "Gemini 4 Neon (Medium)", "Gemini Neon"),
                new ModelOption("gemini-4-carbon-high", "Gemini 4 Carbon (High)", "Gemini Carbon"),
                new ModelOption("gemini-4-carbon-medium", "Gemini 4 Carbon (Medium)", "Gemini Carbon"),
                new ModelOption("gemini-4-hydrogen-high", "Gemini 4 Hydrogen (High)", "Gemini Hydrogen"),
                new ModelOption("claude-opus-5-5-high", "Claude Opus 5.5 (High)", "Claude"),
                new ModelOption("claude-sonnet-5-5-high", "Claude Sonnet 5.5 (High)", "Claude")
            ];
        }

        return new DriverModelCatalog
        {
            Options = new ValueList<ModelOption>(options),
            DefaultModelId = options.FirstOrDefault()?.Id ?? "gemini-4-neon-high",
            LastUpdated = Dates.Now,
            IsLoading = false
        };
    }

    // MARK: - 2. Codex CLI (`~/.codex/config.toml` + `~/.codex/models_cache.json`)

    private DriverModelCatalog DiscoverCodexModels()
    {
        var defaultModel = ReadCodexDefaultModelFromConfig();
        var defaultEffort = ReadCodexDefaultReasoningEffortFromConfig();
        var options = new List<ModelOption>();
        var seen = new HashSet<string>(StringComparer.Ordinal);

        var cachePath = Paths.Append(Paths.Home, ".codex", "models_cache.json");
        JsonDocument? document = null;
        try
        {
            document = JsonDocument.Parse(File.ReadAllBytes(cachePath));
        }
        catch
        {
            // Swift `try? Data(contentsOf:)` + `try? JSONSerialization` — a missing or broken cache is skipped.
        }
        if (document is not null)
        {
            using (document)
            {
                if (document.RootElement.ValueKind == JsonValueKind.Object
                    && StreamJson.ObjArray(document.RootElement, "models") is { } models)
                {
                    foreach (var item in models)
                    {
                        var visibility = (StreamJson.Str(item, "visibility") ?? "list").Lowercased();
                        if (visibility != "list") continue;
                        var slug = StreamJson.Str(item, "slug") ?? StreamJson.Str(item, "id");
                        if (slug is not { Length: > 0 } || seen.Contains(slug)) continue;
                        seen.Add(slug);
                        var label = StreamJson.Str(item, "display_name")?.Trim();
                        var levels = StreamJson.ObjArray(item, "supported_reasoning_levels") is { } supportedLevels
                            ? supportedLevels
                                .Select(level => StreamJson.Str(level, "effort"))
                                .Where(effort => effort is not null)
                                .Select(effort => effort!)
                                .Where(effort => effort.Length > 0)
                                .ToList()
                            : [];
                        options.Add(new ModelOption(
                            slug,
                            label is { Length: > 0 } ? label : slug,
                            "Codex",
                            levels.Count > 0 ? new ValueList<string>(levels) : null));
                    }
                }
            }
        }

        if (defaultModel is { Length: > 0 } def && !seen.Contains(def))
        {
            options.Insert(0, new ModelOption(def, def, "Codex"));
            seen.Add(def);
        }

        if (options.Count == 0)
        {
            options =
            [
                new ModelOption("gpt-6.2-sol", "GPT-6.2-Sol", "Codex"),
                new ModelOption("gpt-6.2-astra", "GPT-6.2-Astra", "Codex"),
                new ModelOption("gpt-6-luna", "GPT-6-Luna", "Codex"),
                new ModelOption("gpt-6-sol", "GPT-6-Sol", "Codex")
            ];
        }

        return new DriverModelCatalog
        {
            Options = new ValueList<ModelOption>(options),
            DefaultModelId = defaultModel,
            DefaultReasoningEffort = defaultEffort,
            LastUpdated = Dates.Now,
            IsLoading = false
        };
    }

    internal string? ReadCodexDefaultModelFromConfig()
    {
        return ReadCodexTopLevelConfigValue("model");
    }

    internal string? ReadCodexDefaultReasoningEffortFromConfig()
    {
        return ReadCodexTopLevelConfigValue("model_reasoning_effort");
    }

    private string? ReadCodexTopLevelConfigValue(string targetKey)
    {
        var configPath = Paths.Append(Paths.Home, ".codex", "config.toml");
        string text;
        try
        {
            text = File.ReadAllText(configPath);
        }
        catch
        {
            return null;
        }
        foreach (var rawLine in text.Split('\n'))
        {
            var line = rawLine.Trim();
            // Stop at first [section] header so we only read top-level keys
            if (line.HasPrefix("[")) break;
            if (line.HasPrefix("#") || line.Length == 0) continue;
            if (line.HasPrefix(targetKey))
            {
                var separator = line.IndexOf('=');
                if (separator < 0) continue;
                var key = line[..separator].Trim();
                if (key != targetKey) continue;
                var value = line[(separator + 1)..].Trim();
                var commentIdx = value.IndexOf('#');
                if (commentIdx >= 0)
                {
                    value = value[..commentIdx].Trim();
                }
                value = value.Trim('"', '\'');
                if (value.Length > 0) return value;
            }
        }
        return null;
    }

    // MARK: - 3. OpenCode CLI (`opencode models` + config default)

    private DriverModelCatalog DiscoverOpenCodeModels(string binaryOverride)
    {
        var defaultModel = ReadOpenCodeDefaultModel();
        var primaryOptions = new List<ModelOption>();
        var builtinOptions = new List<ModelOption>();
        var seen = new HashSet<string>(StringComparer.Ordinal);

        if (EnvironmentResolver.Shared.ResolveBinary(DriverType.OpencodeCLI, binaryOverride) is { } bin
            && RunQuickCLI(bin, ["models"], TimeSpan.FromSeconds(6.0)) is { } output)
        {
            foreach (var rawLine in output.Split('\n'))
            {
                var id = rawLine.Trim();
                if (id.Length == 0 || !id.Contains('/') || id.Contains(' ') || seen.Contains(id)) continue;
                seen.Add(id);

                var slash = id.IndexOf('/');
                var provider = id[..slash];
                var modelSlug = slash + 1 < id.Length ? id[(slash + 1)..] : id;
                var option = new ModelOption(id, $"{modelSlug} ({provider})", provider);

                // Prioritize user-authenticated providers (e.g. deepseek/*, anthropic/*) above built-in free pool
                if (provider.Lowercased() == "opencode")
                {
                    builtinOptions.Add(option);
                }
                else
                {
                    primaryOptions.Add(option);
                }
            }
        }

        var combined = primaryOptions.Concat(builtinOptions).ToList();
        return new DriverModelCatalog
        {
            Options = new ValueList<ModelOption>(combined),
            DefaultModelId = defaultModel ?? primaryOptions.FirstOrDefault()?.Id ?? builtinOptions.FirstOrDefault()?.Id,
            LastUpdated = Dates.Now,
            IsLoading = false
        };
    }

    private string? ReadOpenCodeDefaultModel()
    {
        var home = Paths.Home;
        string[] candidates =
        [
            Paths.Append(home, ".config", "opencode", "opencode.json"),
            Paths.Append(home, ".config", "opencode", "config.json")
        ];
        foreach (var candidate in candidates)
        {
            JsonDocument? document = null;
            try
            {
                document = JsonDocument.Parse(File.ReadAllBytes(candidate));
            }
            catch
            {
                // Swift `try?` — a missing or broken config file is skipped.
            }
            if (document is null) continue;
            using (document)
            {
                if (document.RootElement.ValueKind == JsonValueKind.Object
                    && StreamJson.Str(document.RootElement, "model") is { } model
                    && model.Trim().Length > 0)
                {
                    return model.Trim();
                }
            }
        }
        return null;
    }

    // MARK: - Subprocess Helper with Hard Timeout

    private string? RunQuickCLI(string executable, IReadOnlyList<string> arguments, TimeSpan timeoutSeconds)
    {
        var output = new MemoryStream();
        try
        {
            var result = Subprocess.Run(executable, arguments,
                stdout: data => output.Write(data, 0, data.Length),
                environment: EnvironmentResolver.Shared.ResolvedEnvironment(),
                timeout: timeoutSeconds).GetAwaiter().GetResult();
            if (result.Status != 0 || result.TimedOut || result.OutputTruncated) return null;
            return output.ToArray().LenientUtf8();
        }
        catch
        {
            return null;
        }
    }
}
