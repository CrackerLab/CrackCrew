using System.Text.RegularExpressions;

namespace CrackCrew.Core;

/// <summary>OrchestratorStore+Catalog.swift — live model catalog discovery & 1-click model switching.</summary>
public sealed partial class OrchestratorStore
{
    public void RefreshModelCatalogsInBackground(bool forceRefresh = false)
    {
        DriverType[] drivers = [DriverType.CodexCLI, DriverType.OpencodeCLI, DriverType.AgyCLI, DriverType.OpenAIAPI];
        var overrides = new Dictionary<DriverType, string>();
        foreach (var driver in drivers)
        {
            var overridePath = Agents.FirstOrDefault(agent => agent.Driver == driver && agent.BinaryPath.Length > 0)?.BinaryPath ?? "";
            overrides[driver] = overridePath;
        }
        RefreshModelCatalogs(overrides, forceRefresh);
    }

    public void RefreshModelCatalog(DriverType driver, string binaryOverride = "", bool forceRefresh = false)
    {
        RefreshModelCatalogs(new Dictionary<DriverType, string> { [driver] = binaryOverride }, forceRefresh);
    }

    private void RefreshModelCatalogs(IReadOnlyDictionary<DriverType, string> overrides, bool forceRefresh)
    {
        var service = ModelCatalogService.Shared;
        var request = Guid.NewGuid();
        lock (_gate)
        {
            var loading = new Dictionary<DriverType, DriverModelCatalog>(_modelCatalogs);
            foreach (var driver in overrides.Keys)
            {
                ModelCatalogRequests[driver] = request;
                var catalog = (loading.GetValueOrDefault(driver) ?? service.CachedCatalog(driver)) with { IsLoading = true };
                loading[driver] = catalog;
            }
            if (!CatalogsEqual(_modelCatalogs, loading))
            {
                _modelCatalogs.Clear();
                foreach (var (driver, catalog) in loading) _modelCatalogs[driver] = catalog;
            }
            RaiseChanged(nameof(ModelCatalogs));
        }

        foreach (var (driver, overridePath) in overrides)
        {
            _ = Task.Run(async () =>
            {
                var catalog = await service.FetchCatalog(driver, overridePath, forceRefresh);
                await MainActor.Run(() =>
                {
                    StageModelCatalog(catalog, driver, request);
                    return Task.CompletedTask;
                });
            });
        }
    }

    private void StageModelCatalog(DriverModelCatalog catalog, DriverType driver, Guid request)
    {
        lock (_gate)
        {
            if (ModelCatalogRequests.GetValueOrDefault(driver) != request) return;
            var needsPublication = PendingModelCatalogs.Count == 0;
            PendingModelCatalogs[driver] = (request, catalog);
            if (!needsPublication) return;
        }
        // Coalesce quick completions without hiding them while an unrelated CLI is slow.
        _ = Task.Run(async () =>
        {
            await Task.Delay(60);
            await MainActor.Run(() =>
            {
                PublishModelCatalogs();
                return Task.CompletedTask;
            });
        });
    }

    private void PublishModelCatalogs()
    {
        Dictionary<DriverType, DriverModelCatalog> current;
        lock (_gate)
        {
            current = PendingModelCatalogs
                .Where(pair => ModelCatalogRequests.GetValueOrDefault(pair.Key) == pair.Value.Request)
                .ToDictionary(pair => pair.Key, pair => pair.Value.Catalog);
            PendingModelCatalogs.Clear();
            foreach (var driver in current.Keys) ModelCatalogRequests.Remove(driver);
            var updated = new Dictionary<DriverType, DriverModelCatalog>(_modelCatalogs);
            foreach (var (driver, catalog) in current) updated[driver] = catalog;
            if (!CatalogsEqual(_modelCatalogs, updated))
            {
                _modelCatalogs.Clear();
                foreach (var (driver, catalog) in updated) _modelCatalogs[driver] = catalog;
            }
            RaiseChanged(nameof(ModelCatalogs));
        }
        if (current.TryGetValue(DriverType.OpencodeCLI, out var openCode))
        {
            SyncDynamicOpenCodeFreeAgents(openCode);
        }
    }

    /// Swift compares the dictionaries by value; the C# catalogs are records with value equality.
    private static bool CatalogsEqual(IReadOnlyDictionary<DriverType, DriverModelCatalog> left,
        IReadOnlyDictionary<DriverType, DriverModelCatalog> right)
    {
        if (left.Count != right.Count) return false;
        foreach (var (driver, catalog) in left)
        {
            if (!right.TryGetValue(driver, out var other) || !catalog.Equals(other)) return false;
        }
        return true;
    }

    /// Dynamically aligns built-in free members with live `opencode models` output (zero backend server needed!).
    private void SyncDynamicOpenCodeFreeAgents(DriverModelCatalog catalog)
    {
        if (!CanModifyData) return;
        var liveFreeOptions = catalog.Options.Where(option => option.Id.ToLowerInvariant().HasPrefix("opencode/")).ToList();
        if (liveFreeOptions.Count == 0) return;

        var liveIds = new HashSet<string>(liveFreeOptions.Select(option => option.Id), StringComparer.Ordinal);
        var changed = false;

        // 1. Auto-enable live built-in free models; disable retired ones that OpenCode removed
        var agents = Locked(() => Agents.ToList());
        for (var idx = 0; idx < agents.Count; idx++)
        {
            if (agents[idx].IsFreeBuiltin != true) continue;
            var shouldBeEnabled = liveIds.Contains(agents[idx].ModelId);
            if (agents[idx].IsEnabled != shouldBeEnabled)
            {
                agents[idx] = agents[idx] with { IsEnabled = shouldBeEnabled };
                changed = true;
            }
        }

        // 2. Auto-add any newly launched OpenCode free models
        AgentAccent[] accents = [AgentAccent.Indigo, AgentAccent.Cyan, AgentAccent.Emerald, AgentAccent.Amber, AgentAccent.Purple, AgentAccent.Rose];
        for (var offset = 0; offset < liveFreeOptions.Count; offset++)
        {
            var opt = liveFreeOptions[offset];
            if (agents.Any(agent => agent.Driver == DriverType.OpencodeCLI && agent.ModelId == opt.Id))
            {
                continue;
            }
            var slug = opt.Id.Split('/', 2)[^1];
            var cleanSlug = Regex.Replace(slug, "-free", "", RegexOptions.IgnoreCase).Trim('-', '_', ' ');
            var prettyName = string.Join(" ", cleanSlug.Split('-').Select(token =>
                token.Length <= 3
                    ? token.ToUpperInvariant()
                    : Text.Prefix(token, 1).ToUpperInvariant() + token[1..])) + " Free";
            var rawHandle = Regex.Replace(cleanSlug.ToLowerInvariant(), "[^a-z0-9]", "");
            var handle = rawHandle.Length == 0 ? $"free{offset + 1}" : Text.Prefix(rawHandle, 14);
            if (agents.Any(agent => agent.Handle.ToLowerInvariant() == handle))
            {
                handle += "free";
            }

            var newAgent = new AgentConfig
            {
                Id = $"free-{slug.ToLowerInvariant()}",
                Name = prettyName,
                Handle = handle,
                RoleSummary = "OpenCode 实时同步免费模型 · 零费用",
                Driver = DriverType.OpencodeCLI,
                BinaryPath = "",
                ModelId = opt.Id,
                ReasoningEffort = null,
                ApiBaseURL = "",
                ApiKey = "",
                CustomCommandTemplate = "",
                Accent = accents[offset % accents.Length],
                CanBeOrchestrator = false,
                IsEnabled = true,
                IsFreeBuiltin = true
            };
            agents.Add(newAgent);
            changed = true;
        }

        if (changed)
        {
            Agents = new ValueList<AgentConfig>(agents);
            PersistImmediatelyAsync();
        }
    }

    /// Whether a driver's live catalog discovery is still running
    /// (Swift `modelCatalogs[driver]?.isLoading`) — the loading badge the views render.
    public bool IsCatalogLoading(DriverType driver)
    {
        lock (_gate)
        {
            return _modelCatalogs.TryGetValue(driver, out var catalog) && catalog.IsLoading;
        }
    }

    /// Swift `modelOptions(for driver:)`.
    public List<ModelOption> ModelOptions(DriverType driver)
    {
        lock (_gate)
        {
            if (_modelCatalogs.TryGetValue(driver, out var catalog) && catalog.Options.Count > 0)
            {
                return catalog.Options.ToList();
            }
        }
        return ModelCatalogService.Shared.CachedCatalog(driver).Options.ToList();
    }

    /// Agent-scoped safe model options (strictly isolates OpenCode/API members to their own vendor/provider).
    public List<ModelOption> ModelOptions(AgentConfig agent, bool allowAllIfUnscoped = false)
    {
        var all = ModelOptions(agent.Driver);
        return ModelCatalogService.Shared.FilteredModelOptions(agent, all, allowAllIfUnscoped);
    }

    public string? DefaultModelId(DriverType driver)
    {
        lock (_gate)
        {
            if (_modelCatalogs.TryGetValue(driver, out var catalog) && !string.IsNullOrEmpty(catalog.DefaultModelId))
            {
                return catalog.DefaultModelId;
            }
        }
        return ModelCatalogService.Shared.CachedCatalog(driver).DefaultModelId
            ?? (driver == DriverType.CodexCLI ? ModelCatalogService.Shared.ReadCodexDefaultModelFromConfig() : null);
    }

    public string? DefaultModelId(AgentConfig agent)
    {
        if (agent.Driver == DriverType.OpencodeCLI)
        {
            var scoped = ModelOptions(agent);
            if (DefaultModelId(DriverType.OpencodeCLI) is { } def && scoped.Any(option => option.Id == def))
            {
                return def;
            }
            return scoped.FirstOrDefault()?.Id;
        }
        return DefaultModelId(agent.Driver);
    }

    /// Human-readable active model info for an agent (distinguishing explicit selection vs inherited CLI default).
    public (string ShortLabel, string RawId, bool IsDefault) EffectiveModelDisplay(AgentConfig agent)
    {
        var explicitId = agent.ModelId.Trim();
        if (explicitId.Length > 0)
        {
            var friendly = FriendlyModelLabel(explicitId, agent.Driver);
            return (friendly, explicitId, false);
        }
        if (DefaultModelId(agent) is { } def && def.Length > 0)
        {
            var friendlyDefault = FriendlyModelLabel(def, agent.Driver);
            return ($"{friendlyDefault} (默认)", def, true);
        }
        return ("CLI 默认", "", true);
    }

    public string FriendlyModelLabel(string rawId, DriverType? driver = null)
    {
        var trimmed = rawId.Trim();
        if (trimmed.Length == 0) return "CLI 默认";
        if (driver is { } knownDriver && ModelOptions(knownDriver).FirstOrDefault(option => option.Id == trimmed) is { } match)
        {
            return match.DisplayName;
        }
        return ModelCatalogService.Shared.FriendlyLabel(trimmed, driver);
    }

    /// Switches an agent's active model on the fly and clears stale CLI sessions so the next message runs on the new model.
    public void SwitchAgentModel(string agentId, string newModelId)
    {
        if (!CanModifyData) return;
        var agents = Locked(() => Agents.ToList());
        var idx = agents.FindIndex(agent => agent.Id == agentId);
        if (idx < 0) return;
        var cleaned = newModelId.Trim();
        if (agents[idx].ModelId == cleaned) return;

        ConfigurationRevisions[agentId] = ConfigurationRevisions.GetValueOrDefault(agentId) + 1;
        agents[idx] = agents[idx] with { ModelId = cleaned };
        Agents = new ValueList<AgentConfig>(agents);
        foreach (var stored in Rooms)
        {
            stored.AgentSessions.Remove(agentId);
        }
        ClearWorkspaceDedupCache(agentId);

        var updatedAgent = agents[idx];
        var display = EffectiveModelDisplay(updatedAgent);
        PersistImmediatelyAsync();
        ShowToast($"已将 {updatedAgent.Name} 切至 {display.ShortLabel}，下一轮生效");
    }

    public List<string> SupportedReasoningEfforts(DriverType driver, string modelId)
    {
        if (driver == DriverType.CodexCLI)
        {
            lock (_gate)
            {
                if (_modelCatalogs.TryGetValue(DriverType.CodexCLI, out var catalog))
                {
                    var trimmed = modelId.Trim();
                    var target = trimmed.Length == 0 ? (catalog.DefaultModelId ?? "") : trimmed;
                    if (catalog.Options.FirstOrDefault(option => option.Id == target) is { } opt
                        && opt.SupportedEfforts is { } levels && levels.Count > 0)
                    {
                        return levels.ToList();
                    }
                }
            }
        }
        return ModelCatalogService.Shared.SupportedReasoningEfforts(driver, modelId);
    }

    public (string ShortLabel, string RawLevel, bool IsDefault) EffectiveReasoningEffortDisplay(AgentConfig agent)
    {
        var explicitLevel = (agent.ReasoningEffort ?? "").Trim();
        if (explicitLevel.Length > 0)
        {
            return (ModelCatalogService.EffortShortBadge(explicitLevel), explicitLevel, false);
        }
        var detected = ModelCatalogService.Shared.EffectiveReasoningEffort(agent);
        if (detected.level.Length > 0)
        {
            return ($"{ModelCatalogService.EffortShortBadge(detected.level)} (默认)", detected.level, true);
        }
        return ("默认深度", "", true);
    }

    public void SwitchAgentReasoningEffort(string agentId, string newEffort)
    {
        if (!CanModifyData) return;
        var agents = Locked(() => Agents.ToList());
        var idx = agents.FindIndex(agent => agent.Id == agentId);
        if (idx < 0) return;
        var cleaned = newEffort.Trim();
        var current = (agents[idx].ReasoningEffort ?? "").Trim();
        if (current == cleaned) return;

        ConfigurationRevisions[agentId] = ConfigurationRevisions.GetValueOrDefault(agentId) + 1;
        agents[idx] = agents[idx] with { ReasoningEffort = cleaned.Length == 0 ? null : cleaned };
        Agents = new ValueList<AgentConfig>(agents);
        foreach (var stored in Rooms)
        {
            stored.AgentSessions.Remove(agentId);
        }
        ClearWorkspaceDedupCache(agentId);

        var updatedAgent = agents[idx];
        var display = EffectiveReasoningEffortDisplay(updatedAgent);
        PersistImmediatelyAsync();
        ShowToast($"已将 {updatedAgent.Name} 思考深度切至 {display.ShortLabel}，下一轮生效");
    }
}
