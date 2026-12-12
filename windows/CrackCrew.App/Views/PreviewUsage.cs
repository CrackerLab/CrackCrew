using System.Windows;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// CRACKCREW_PREVIEW=usage | usage-room | usage-model | usage-empty — the usage dashboard of
/// <see cref="UsageDashboardView"/> against a fixture ledger (≈56 entries across four rooms, four
/// agents, five models and the last 30 days, several of them from today). The ledger is seeded with
/// the same fixture style the checks in <c>CrackCrew.Checks.RoomsChecks</c> use: <c>UsageLedgerEntry</c>
/// records handed to the store in one batch, so no CLI run is needed.
/// </summary>
public static class PreviewUsage
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        switch (name)
        {
            case "usage":
            case "usage-room":
            case "usage-model":
            case "usage-empty":
                break;
            default:
                return false;
        }

        var view = new UsageDashboardView(store, onClose: () => { }, onJumpToRoom: _ => { });
        var window = new Window
        {
            Title = "CrackCrew — UsageDashboardView",
            Width = 1080, Height = 740,
            WindowStartupLocation = WindowStartupLocation.CenterScreen,
            Background = ViewKit.Brush("DetailCanvasBackgroundBrush"),
            Content = view
        };

        window.Loaded += async (_, _) =>
        {
            while (store.IsLoadingData) await Task.Delay(40);

            if (name != "usage-empty")
            {
                store.UsageEntries = new ValueList<UsageLedgerEntry>(SeedLedger(store));
            }

            switch (name)
            {
                case "usage-room":
                    view.PreviewSelectTab(UsageDashboardTab.ByRoom);
                    break;
                case "usage-model":
                    view.PreviewSelectModel("neon|gemini-4-neon-high");
                    view.PreviewHoverHeatmapDay(DateTimeOffset.Now.StartOfDay());
                    break;
            }

            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }

    private static List<UsageLedgerEntry> SeedLedger(OrchestratorStore store)
    {
        var roster = AgentConfig.DefaultRoster();
        var neon = roster.First(agent => agent.Id == "neon");
        var gpt = roster.First(agent => agent.Id == "gpt");
        var deepseek = roster.First(agent => agent.Id == "deepseek");
        var freeAgent = roster.First(agent => agent.Id == "free-ds-41");

        var migration = store.CreateNewRoom("数据看板迁移");
        var login = store.CreateNewRoom("重写登录页");
        var crawler = store.CreateNewRoom("夜间爬虫调优");
        var archivedId = Guid.NewGuid(); // a room whose task group is gone (已删除 bucket)
        const string archivedTitle = "已归档的重构实验";

        var now = DateTimeOffset.Now;
        var random = new Random(20261210); // fixed seed so the screenshot is reproducible
        (Guid RoomId, string RoomTitle, AgentConfig Agent, string ModelId, bool Free)[] plans =
        {
            (migration.Id, migration.Title, neon, "gemini-4-neon-high", false),
            (migration.Id, migration.Title, freeAgent, "opencode/deepseek-v4.1-flash-free", true),
            (login.Id, login.Title, gpt, "gpt-6.2", false),
            (login.Id, login.Title, deepseek, "deepseek/deepseek-chat", false),
            (crawler.Id, crawler.Title, deepseek, "deepseek/deepseek-reasoner", false),
            (crawler.Id, crawler.Title, neon, "gemini-4-neon-high", false),
            (archivedId, archivedTitle, gpt, "gpt-6.2", false)
        };

        var entries = new List<UsageLedgerEntry>();
        for (var index = 0; index < 56; index++)
        {
            var plan = plans[index % plans.Length];
            // Weight recent days heavier; index 0..3 land within today.
            var dayBack = index < 4 ? 0 : random.Next(0, 30);
            var timestamp = now
                .AddDays(-dayBack)
                .AddHours(-random.Next(0, Math.Max(1, now.Hour)))
                .AddMinutes(-random.Next(0, 55));

            var cacheRead = random.Next(4_000, 140_000);
            var uncached = random.Next(600, 16_000);
            var output = random.Next(500, 9_000);
            var usageReported = index % 19 != 7; // a few rounds never reported usage
            var usage = new TokenUsageSnapshot
            {
                InputTokens = cacheRead + uncached,
                CacheReadTokens = cacheRead,
                OutputTokens = output,
                ThinkingTokens = plan.Agent == deepseek && plan.ModelId.Contains("reasoner")
                    ? random.Next(800, 6_000)
                    : 0,
                CostUSD = index % 9 == 0 && !plan.Free ? Math.Round(random.NextDouble() * 0.8 + 0.05, 4) : null
            };

            entries.Add(new UsageLedgerEntry
            {
                Timestamp = timestamp,
                RoomId = plan.RoomId,
                RoomTitle = plan.RoomTitle,
                AgentId = plan.Agent.Id,
                AgentName = plan.Agent.Name,
                Driver = plan.Agent.Driver,
                ModelId = plan.ModelId,
                Usage = usageReported ? usage : new TokenUsageSnapshot(),
                DurationSeconds = Math.Round(random.NextDouble() * 80 + 3, 1),
                IsFreePool = plan.Agent.IsFreePoolAgent,
                UsageReported = usageReported
            });
        }
        return entries;
    }
}
