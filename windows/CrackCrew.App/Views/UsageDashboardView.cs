using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Effects;
using CrackCrew.Core;
using WpfShapes = System.Windows.Shapes;

namespace CrackCrew.App.Views;

public enum UsageDashboardTab
{
    ByModel,
    ByRoom
}

public static class UsageDashboardTabExtensions
{
    public static string Title(this UsageDashboardTab tab) => tab switch
    {
        UsageDashboardTab.ByModel => "按模型统计",
        _ => "按对话统计"
    };
}

public enum UsageTimeRange
{
    Today,
    Last7Days,
    All
}

public static class UsageTimeRangeExtensions
{
    public static string Title(this UsageTimeRange range) => range switch
    {
        UsageTimeRange.Today => "今日",
        UsageTimeRange.Last7Days => "近 7 天",
        _ => "全部"
    };

    /// `cal.startOfDay(for: Date())` / six days back / `nil` for 全部.
    public static DateTimeOffset? CutoffDate(this UsageTimeRange range) => range switch
    {
        UsageTimeRange.Today => Dates.Now.StartOfDay(),
        UsageTimeRange.Last7Days => Dates.Now.StartOfDay().AddDays(-6),
        _ => null
    };
}

/// <summary>
/// Transparent per-1M-token USD reference rates (used only when CLI doesn't report exact cost; free
/// models always $0). Port of `ModelPricingEstimator` in UsageDashboardView.swift.
/// </summary>
public static class ModelPricingEstimator
{
    public sealed record Rates(double InputPer1M, double CacheReadPer1M, double OutputPer1M);

    public static Rates RatesFor(string modelId, DriverType driver, bool isFreePool)
    {
        var lower = modelId.ToLowerInvariant();
        if (isFreePool || lower.StartsWith("opencode/", StringComparison.Ordinal) || lower.Contains("-free"))
        {
            return new Rates(0, 0, 0);
        }
        if (lower.Contains("deepseek"))
        {
            // DeepSeek V3/V4 reference API pricing (~$0.28 in / $0.028 cache / $0.42–1.10 out)
            return lower.Contains("pro") || lower.Contains("reasoner")
                ? new Rates(0.55, 0.07, 2.19)
                : new Rates(0.27, 0.03, 1.10);
        }
        if (lower.Contains("claude-opus"))
        {
            return new Rates(15.0, 1.50, 75.0);
        }
        if (lower.Contains("claude-sonnet") || lower.Contains("claude"))
        {
            return new Rates(3.0, 0.30, 15.0);
        }
        if (lower.Contains("hydrogen") || lower.Contains("flash") || lower.Contains("mini") || lower.Contains("luna"))
        {
            return new Rates(0.30, 0.075, 1.20);
        }
        if (lower.Contains("carbon") || lower.Contains("astra") || lower.Contains("terra"))
        {
            return new Rates(1.25, 0.31, 5.0);
        }
        if (lower.Contains("neon") || lower.Contains("gemini"))
        {
            return new Rates(2.00, 0.20, 12.0);
        }
        if (lower.Contains("gpt") || driver == DriverType.CodexCLI)
        {
            return new Rates(2.50, 0.25, 10.0);
        }
        if (lower.Contains("minimax"))
        {
            return new Rates(0.30, 0.03, 1.20);
        }
        return new Rates(1.00, 0.10, 4.00);
    }

    public static (double ActualUSD, double SavedByCacheUSD) EstimateCostUSD(UsageLedgerEntry entry)
    {
        if (entry.IsFreePool || entry.ModelId.ToLowerInvariant().StartsWith("opencode/", StringComparison.Ordinal))
        {
            return (0, 0);
        }
        var rates = RatesFor(entry.ModelId, entry.Driver, entry.IsFreePool);
        var uncached = entry.Usage.UncachedInputTokens / 1_000_000.0;
        var cached = entry.Usage.CacheReadTokens / 1_000_000.0;
        var output = entry.Usage.OutputTokens / 1_000_000.0;

        double estimatedActual;
        if (entry.Usage.CostUSD is { } reported && reported > 0)
        {
            estimatedActual = reported;
        }
        else
        {
            estimatedActual = uncached * rates.InputPer1M + cached * rates.CacheReadPer1M + output * rates.OutputPer1M;
        }
        var saved = Math.Max(0, cached * (rates.InputPer1M - rates.CacheReadPer1M));
        return (estimatedActual, saved);
    }

    public static string FormatUSD(double amount, bool isFreeOnly = false)
    {
        if (isFreeOnly || amount <= 0.00001) return "$0.00";
        if (amount < 0.01) return Text.Format(CultureInfo.InvariantCulture, "${0:0.0000}", amount);
        if (amount < 10.0) return Text.Format(CultureInfo.InvariantCulture, "${0:0.000}", amount);
        return Text.Format(CultureInfo.InvariantCulture, "${0:0.00}", amount);
    }
}

/// <summary>
/// UsageDashboardView.swift — the QuotaView-inspired Token, Cost, Cache Hit Rate &amp; Activity
/// Heatmap dashboard shown in place of the chat canvas. The Swift Charts bar chart and the 52-week
/// heatmap are drawn by <see cref="UsageTrendChart"/> and <see cref="UsageHeatmapChart"/>; the
/// horizontal model/room bars are plain WPF shapes like their SwiftUI GeometryReader originals.
/// </summary>
public sealed class UsageDashboardView : StoreView
{
    private readonly Action _onClose;
    private readonly Action<Guid> _onJumpToRoom;

    // `@State private var …`
    private UsageDashboardTab _activeTab = UsageDashboardTab.ByModel;
    private UsageTimeRange _timeRange = UsageTimeRange.Last7Days;
    private string? _selectedModelKey; // nil = 全部模型; non-nil = single model drill-down
    private HeatmapDayCell? _hoveredHeatmapDay;

    // Rebuilt on every `Update()`; kept for the hover plumbing and the previews.
    private HeatmapData? _heatmap;
    private TextBlock? _heatmapSubtitle;
    private UsageHeatmapChart? _heatmapChart;

    public UsageDashboardView(OrchestratorStore store, Action onClose, Action<Guid> onJumpToRoom) : base(store)
    {
        _onClose = onClose;
        _onJumpToRoom = onJumpToRoom;
        MinWidth = 720;
        MinHeight = 480;
    }

    /// Only the data this dashboard displays rebuilds it — chat streaming and hover chatter must not.
    protected override bool RefreshesOn(string? propertyName)
        => propertyName is null or nameof(OrchestratorStore.UsageEntries)
            or nameof(OrchestratorStore.Rooms) or nameof(OrchestratorStore.Agents);

    // Preview hooks (CRACKCREW_PREVIEW=usage*); the production flow goes through the buttons.
    internal void PreviewSelectTab(UsageDashboardTab tab)
    {
        _activeTab = tab;
        Update();
    }

    internal void PreviewSelectModel(string? modelKey)
    {
        _selectedModelKey = modelKey;
        Update();
    }

    internal void PreviewHoverHeatmapDay(DateTimeOffset day)
    {
        var cell = _heatmap?.Columns.SelectMany(column => column)
            .FirstOrDefault(candidate => candidate.Id == day && !candidate.IsFuture);
        _heatmapChart?.PreviewSetHover(cell);
        _hoveredHeatmapDay = cell;
        UpdateHeatmapSubtitle();
    }

    // MARK: - Filtered & Aggregated Data

    private List<UsageLedgerEntry> TimeFilteredEntries()
        => _timeRange.CutoffDate() is not { } cutoff
            ? Store.UsageEntries.ToList()
            : Store.UsageEntries.Where(entry => entry.Timestamp >= cutoff).ToList();

    /// Entries scoped to BOTH timeRange and selectedModelKey (when in By-Model tab).
    private List<UsageLedgerEntry> ScopedEntries(List<UsageLedgerEntry> timeFilteredEntries)
        => _activeTab == UsageDashboardTab.ByModel && _selectedModelKey is { } key
            ? timeFilteredEntries.Where(entry => ModelKey(entry) == key).ToList()
            : timeFilteredEntries;

    /// All-time entries scoped ONLY by selectedModelKey (for the multi-week Activity Heatmap!).
    private List<UsageLedgerEntry> HeatmapEntries()
        => _activeTab == UsageDashboardTab.ByModel && _selectedModelKey is { } key
            ? Store.UsageEntries.Where(entry => ModelKey(entry) == key).ToList()
            : Store.UsageEntries.ToList();

    /// All models present in the current time window (for the model filter bar & comparison list).
    private List<ModelBucket> AllModelBucketsInRange(List<UsageLedgerEntry> timeFilteredEntries)
        => BuildModelBuckets(timeFilteredEntries);

    /// All models ever recorded (so a selected model chip remains selectable across time ranges).
    private List<ModelBucket> AllModelBucketsEver()
        => BuildModelBuckets(Store.UsageEntries.ToList());

    private List<RoomBucket> RoomBuckets(List<UsageLedgerEntry> timeFilteredEntries)
        => timeFilteredEntries
            .GroupBy(entry => entry.RoomId)
            .Select(group =>
            {
                var list = group.ToList();
                var latest = list.MaxBy(entry => entry.Timestamp)!;
                var liveRoom = Store.Rooms.FirstOrDefault(room => room.Id == group.Key);
                var metrics = new AggregateMetrics(list);
                return new RoomBucket(
                    group.Key,
                    liveRoom?.Title ?? latest.RoomTitle,
                    liveRoom != null,
                    latest.Timestamp,
                    metrics);
            })
            .OrderByDescending(bucket => bucket.Metrics.TotalTokens)
            .ToList();

    private List<ModelBucket> BuildModelBuckets(List<UsageLedgerEntry> entries)
        => entries
            .GroupBy(ModelKey)
            .Select(group =>
            {
                var list = group.ToList();
                var first = list[0];
                var agent = Store.Agents.FirstOrDefault(candidate => candidate.Id == first.AgentId);
                return new ModelBucket(
                    group.Key,
                    agent,
                    agent?.Name ?? first.AgentName,
                    first.ModelId,
                    Store.FriendlyModelLabel(first.ModelId, first.Driver),
                    first.Driver,
                    first.IsFreePool,
                    new AggregateMetrics(list));
            })
            .OrderByDescending(bucket => bucket.Metrics.TotalTokens)
            .ToList();

    private static string ModelKey(UsageLedgerEntry entry) => $"{entry.AgentId}|{entry.ModelId}";

    // MARK: - Body

    protected override void Update()
    {
        var timeFilteredEntries = TimeFilteredEntries();
        var scopedEntries = ScopedEntries(timeFilteredEntries);
        var summary = new AggregateMetrics(scopedEntries);
        var allModelBucketsInRange = AllModelBucketsInRange(timeFilteredEntries);
        var allModelBucketsEver = AllModelBucketsEver();
        var displayedModelBuckets = _selectedModelKey is { } key
            ? allModelBucketsInRange.Where(bucket => bucket.Id == key).ToList()
            : allModelBucketsInRange;
        var roomBuckets = RoomBuckets(timeFilteredEntries);
        var timeline = TimelineData(scopedEntries);
        var heatmap = HeatmapMatrix(HeatmapEntries());
        _heatmap = heatmap;
        _hoveredHeatmapDay = null;

        var column = ViewKit.Column(16);
        if (Store.UsageEntries.Count == 0)
        {
            var emptyState = EmptyStateCard();
            emptyState.Margin = new Thickness(0, 56, 0, 0);
            column.Children.Add(emptyState);
        }
        else
        {
            if (_activeTab == UsageDashboardTab.ByModel && allModelBucketsEver.Count > 0)
            {
                column.Children.Add(ModelScopeFilterBar(allModelBucketsEver));
            }

            if (scopedEntries.Count == 0)
            {
                column.Children.Add(FilteredEmptyBanner());
            }
            else
            {
                column.Children.Add(KpiSummaryGrid(summary));

                if (_activeTab == UsageDashboardTab.ByModel)
                {
                    column.Children.Add(TrendChartCard(timeline, allModelBucketsEver));
                    column.Children.Add(ActivityHeatmapCard(heatmap));
                    column.Children.Add(ModelComparisonCard(displayedModelBuckets));
                }
                else
                {
                    column.Children.Add(RoomRankingChartCard(roomBuckets));
                    column.Children.Add(RoomBreakdownListCard(roomBuckets));
                }
            }
        }

        // `.frame(maxWidth: 900).frame(maxWidth: .infinity)` — a centered content column.
        var center = new Grid
        {
            MaxWidth = 900,
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(24, 64, 24, 28)
        };
        center.Children.Add(column);
        var scroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Content = center
        };

        // ZStack(alignment: .top): the floating HUD sits above the scrolling canvas.
        var root = new Grid { Background = ViewKit.Brush("DetailCanvasBackgroundBrush") };
        root.Children.Add(scroll);
        var hud = TopUsageHUD();
        Grid.SetZIndex(hud, 1);
        root.Children.Add(hud);

        Content = root;
    }

    // MARK: - Top Floating Liquid Glass HUD

    private FrameworkElement TopUsageHUD()
    {
        // GlassGroup on pre-macOS-26 renders just the content: a floating row of glass capsules.
        var row = ViewKit.Row(10);

        row.Children.Add(GlassCapsuleButton(new Thickness(12, 0, 12, 0), () => _onClose(),
            content: BackButtonFace()));

        row.Children.Add(ViewKit.Spacer());

        // Center Segmented Switch: By Model | By Room
        var tabs = ViewKit.Row(3);
        foreach (UsageDashboardTab tab in Enum.GetValues(typeof(UsageDashboardTab)))
        {
            var current = tab;
            var selected = _activeTab == tab;
            var face = ViewKit.Caption(current.Title(), 12, selected ? FontWeights.SemiBold : FontWeights.Regular,
                selected ? "TextPrimaryBrush" : "TextSecondaryBrush");
            face.Height = 24;
            face.VerticalAlignment = VerticalAlignment.Center;
            var button = PillButton(face, 12, new Thickness(12, 0, 12, 0), () =>
                {
                    _activeTab = current;
                    Update();
                },
                fill: selected ? ViewKit.Brush("SidebarRowSelectedFillBrush") : null);
            button.Height = 24;
            tabs.Children.Add(button);
        }
        row.Children.Add(new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(4),
            Child = tabs
        });

        row.Children.Add(ViewKit.Spacer());

        // Right: Time Range Filter Capsule
        var ranges = ViewKit.Row(2);
        foreach (UsageTimeRange range in Enum.GetValues(typeof(UsageTimeRange)))
        {
            var current = range;
            var selected = _timeRange == range;
            var face = ViewKit.Caption(current.Title(), 11.5, selected ? FontWeights.SemiBold : FontWeights.Regular,
                selected ? "TextPrimaryBrush" : "TextSecondaryBrush");
            face.Height = 24;
            face.VerticalAlignment = VerticalAlignment.Center;
            var button = PillButton(face, 12, new Thickness(9, 0, 9, 0), () =>
                {
                    _timeRange = current;
                    Update();
                },
                fill: selected ? ViewKit.Brush("SidebarRowSelectedFillBrush") : null);
            button.Height = 24;
            ranges.Children.Add(button);
        }
        row.Children.Add(new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(4),
            Child = ranges
        });

        if (Store.UsageEntries.Count > 0)
        {
            var trash = GlassCapsuleButton(new Thickness(0), ShowClearConfirm,
                content: ViewKit.Icon("trash", 11.5, "TextSecondaryBrush"),
                toolTip: "清空用量统计账本");
            trash.Width = 32;
            trash.Height = 32;
            row.Children.Add(trash);
        }

        row.Margin = new Thickness(18, 11, 18, 0);
        row.VerticalAlignment = VerticalAlignment.Top;
        return row;
    }

    private static FrameworkElement BackButtonFace()
    {
        var row = ViewKit.Row(5);
        row.Children.Add(ViewKit.Icon("chevron.left", 11.5, "TextPrimaryBrush"));
        row.Children.Add(ViewKit.Caption("返回群聊", 12.5, FontWeights.Medium, "TextPrimaryBrush"));
        return row;
    }

    // MARK: - Model Filter Bar (Compact Dropdown Menu Picker — Scales Cleanly to Many Models)

    private FrameworkElement ModelScopeFilterBar(List<ModelBucket> allModelBucketsEver)
    {
        var activeBucket = _selectedModelKey is { } key
            ? allModelBucketsEver.FirstOrDefault(bucket => bucket.Id == key)
            : null;

        var row = ViewKit.Row(10);
        row.Children.Add(ViewKit.Caption("统计范围", 11.5, FontWeights.Medium, "TextSecondaryBrush"));

        var face = ViewKit.Row(7);
        if (activeBucket is { } bucket)
        {
            face.Children.Add(new ModelBrandAvatarView(bucket.Agent, bucket.AgentName, 16));
            face.Children.Add(ViewKit.Caption(bucket.AgentName, 12, FontWeights.SemiBold, "TextPrimaryBrush"));
            face.Children.Add(ViewKit.Caption(bucket.IsFreePool ? "免费" : bucket.ShortModelTag, 10.5,
                FontWeights.Normal, "TextSecondaryBrush"));
        }
        else
        {
            face.Children.Add(ViewKit.Icon("square.grid.2x2", 11, "AppleBlueBrush"));
            face.Children.Add(ViewKit.Caption("全部模型", 12, FontWeights.SemiBold, "TextPrimaryBrush"));
            face.Children.Add(new Border
            {
                Background = ViewKit.Brush("SubtlePillFillBrush"),
                CornerRadius = new CornerRadius(7),
                Padding = new Thickness(5.5, 1, 5.5, 1),
                VerticalAlignment = VerticalAlignment.Center,
                Child = ViewKit.Caption(allModelBucketsEver.Count.ToString(CultureInfo.InvariantCulture), 10.5,
                    FontWeights.Normal, "TextSecondaryBrush", monospacedDigits: true)
            });
        }
        face.Children.Add(ViewKit.Icon("chevron.up.chevron.down", 9, "TextTertiaryBrush"));

        var menuButton = PillButton(face, 15, new Thickness(11, 0, 11, 0), () => { },
            fill: ViewKit.Brush("IncomingBubbleFillBrush"),
            hoverFill: ViewKit.Brush("SidebarRowHoverFillBrush"),
            toolTip: "切换查看全部模型总览或单个模型的详细用量与缓存命中率");
        menuButton.Height = 30;
        menuButton.BorderThickness = new Thickness(0.7);
        menuButton.BorderBrush = ViewKit.Brush("HairlineSubtleBrush");

        var menu = new ContextMenu { Placement = PlacementMode.Bottom, PlacementTarget = menuButton };
        menu.Items.Add(MenuItem($"全部模型（共 {allModelBucketsEver.Count} 个）",
            _selectedModelKey == null, () => SelectModel(null)));
        if (allModelBucketsEver.Count > 0)
        {
            menu.Items.Add(new Separator());
            foreach (var candidate in allModelBucketsEver)
            {
                var item = candidate;
                var tag = item.IsFreePool ? "免费池" : item.ShortModelTag;
                var title = $"{item.AgentName} · {tag}（{FormatCompactTokens(item.Metrics.TotalTokens)}）";
                menu.Items.Add(MenuItem(title, _selectedModelKey == item.Id, () => SelectModel(item.Id)));
            }
        }
        menuButton.Click += (_, _) => menu.IsOpen = true;

        row.Children.Add(menuButton);

        if (activeBucket != null)
        {
            var clearFace = ViewKit.Row(3);
            clearFace.Children.Add(ViewKit.Icon("xmark", 8.5, "TextSecondaryBrush"));
            clearFace.Children.Add(ViewKit.Caption("清除筛选", 11, FontWeights.Medium, "TextSecondaryBrush"));
            row.Children.Add(PillButton(clearFace, 9, new Thickness(8, 4, 8, 4), () => SelectModel(null),
                fill: ViewKit.Brush("SubtlePillFillBrush")));
        }

        row.Children.Add(ViewKit.Spacer());
        return row;
    }

    private void SelectModel(string? modelKey)
    {
        _selectedModelKey = modelKey;
        Update();
    }

    private static MenuItem MenuItem(string title, bool isChecked, Action onClick)
    {
        var header = ViewKit.Row(6);
        if (isChecked)
        {
            header.Children.Add(ViewKit.Icon("checkmark", 11, "TextPrimaryBrush"));
        }
        else
        {
            header.Children.Add(new Border { Width = 11 });
        }
        header.Children.Add(ViewKit.Caption(title, 12.5, FontWeights.Normal, "TextPrimaryBrush"));
        var item = new MenuItem { Header = header };
        item.Click += (_, _) => onClick();
        return item;
    }

    // MARK: - 4 QuotaView-Style KPI Summary Cards (Including Cache Hit Rate & Estimated Cost)

    private FrameworkElement KpiSummaryGrid(AggregateMetrics summary)
    {
        var hitPct = summary.CacheHitRate * 100.0;
        var cacheTint = CacheRateColor(summary.CacheHitRate);
        var allFree = summary.CallCount > 0 && summary.FreeCallCount == summary.CallCount;

        var grid = new Grid();
        for (var index = 0; index < 4; index++)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        }

        // Card 1: Total Tokens
        grid.Children.Add(WrapCard(KpiCard(
            summary.UnreportedCallCount > 0 ? "已报告 Token" : "总 Token 消耗",
            "chart.bar.fill",
            ViewKit.Color("AppleBlueBrush"),
            FormatCompactTokens(summary.TotalTokens),
            $"输入 {FormatCompactTokens(summary.InputTokens)} · 输出 {FormatCompactTokens(summary.OutputTokens)}"), 0));

        // Card 2: Prompt Cache Hit Rate (with QuotaView-style circular gauge ring!)
        var hitHeader = ViewKit.Row(0);
        hitHeader.Height = 20;
        hitHeader.Children.Add(IconLabel("缓存命中率", "bolt.circle.fill", "TextSecondaryBrush"));
        hitHeader.Children.Add(ViewKit.Spacer());
        hitHeader.Children.Add(RingGauge(Math.Min(1.0, Math.Max(0.0, summary.CacheHitRate)), cacheTint,
            ViewKit.Brush("SubtlePillFillBrush")));
        var hitCard = ViewKit.Column(10);
        hitCard.Children.Add(hitHeader);
        var hitValue = ViewKit.Caption(Text.Format(CultureInfo.InvariantCulture, "{0:0.0}%", hitPct), 24,
            FontWeights.Bold, "TextPrimaryBrush", monospacedDigits: true);
        hitValue.Foreground = cacheTint;
        hitCard.Children.Add(hitValue);
        hitCard.Children.Add(ViewKit.Caption(
            summary.SavedByCacheUSD > 0.0001
                ? $"命中 {FormatCompactTokens(summary.CacheReadTokens)} · 省 {ModelPricingEstimator.FormatUSD(summary.SavedByCacheUSD)}"
                : $"已命中 {FormatCompactTokens(summary.CacheReadTokens)} · 减少重复输入",
            10.5, FontWeights.Normal, "TextTertiaryBrush"));
        grid.Children.Add(WrapCard(Surface(hitCard, 14, height: 108), 1));

        // Card 3: Estimated Cost (Reference Pricing, $0 for Free Pool)
        grid.Children.Add(WrapCard(KpiCard(
            "估算费用 (USD)",
            "dollarsign.circle.fill",
            allFree ? ViewKit.Color("AppleGreenBrush") : ViewKit.Color("AppleOrangeBrush"),
            ModelPricingEstimator.FormatUSD(summary.EstimatedCostUSD, isFreeOnly: allFree),
            allFree
                ? "当前全部为 OpenCode 免费池 · 零成本"
                : summary.SavedByCacheUSD > 0.0001
                    ? $"按官方参考价 · 缓存约省 {ModelPricingEstimator.FormatUSD(summary.SavedByCacheUSD)}"
                    : "按各模型官方公开单价估算 · 仅供参考"), 2));

        // Card 4: Calls & Thinking Breakdown
        var avgText = Text.Format(CultureInfo.InvariantCulture, "{0:0.0}", summary.AvgDurationSeconds);
        var callFootnote = summary.UnreportedCallCount > 0
            ? $"其中 {summary.UnreportedCallCount} 次用量未知"
            : summary.ThinkingTokens > 0
                ? $"均耗 {avgText}s · 思考 {FormatCompactTokens(summary.ThinkingTokens)}"
                : $"均耗 {avgText}s · 免费分担 {summary.FreeCallCount} 次";
        grid.Children.Add(WrapCard(KpiCard(
            "调用轮次",
            "arrow.triangle.2.circlepath",
            Color.FromRgb(0xAD, 0x5C, 0xF5), // Swift Color(red: 0.68, green: 0.36, blue: 0.96)
            summary.CallCount.ToString(CultureInfo.InvariantCulture),
            callFootnote), 3));

        return grid;
    }

    private FrameworkElement KpiCard(string title, string icon, Color iconColor, string value, string footnote)
    {
        var column = ViewKit.Column(10);
        var header = ViewKit.Row(0);
        header.Height = 20;
        header.Children.Add(IconLabel(title, icon, "TextSecondaryBrush"));
        header.Children.Add(ViewKit.Spacer());
        header.Children.Add(AccentDot(iconColor));
        column.Children.Add(header);
        column.Children.Add(ViewKit.Caption(value, 24, FontWeights.Bold, "TextPrimaryBrush", monospacedDigits: true));
        column.Children.Add(ViewKit.Caption(footnote, 10.5, FontWeights.Normal, "TextTertiaryBrush"));
        return Surface(column, 14, height: 108);
    }

    private static FrameworkElement WrapCard(FrameworkElement card, int column)
    {
        card.Margin = new Thickness(0, 0, column < 3 ? 12 : 0, 0);
        Grid.SetColumn(card, column);
        return card;
    }

    private static FrameworkElement IconLabel(string title, string icon, string brushKey)
    {
        var row = ViewKit.Row(4);
        row.Children.Add(ViewKit.Icon(icon, 11, brushKey));
        row.Children.Add(ViewKit.Caption(title, 11.5, FontWeights.Medium, brushKey));
        return row;
    }

    /// `Circle().fill(iconColor.opacity(0.18))` with the solid 5pt core on top.
    private static FrameworkElement AccentDot(Color color)
    {
        var grid = new Grid { Width = 10, Height = 10 };
        grid.Children.Add(new WpfShapes.Ellipse { Fill = Solid(color, 0.18) });
        grid.Children.Add(new WpfShapes.Ellipse
        {
            Width = 5,
            Height = 5,
            Fill = Solid(color, 1),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        });
        return grid;
    }

    /// `Circle().trim(from: 0, to: fraction)` — an arc drawn with WPF path geometry.
    private static FrameworkElement RingGauge(double fraction, Brush tint, Brush track,
        double size = 20, double stroke = 2.8)
    {
        var canvas = new Canvas { Width = size, Height = size };
        var inset = stroke / 2;
        var radius = size / 2 - inset;
        var center = size / 2;

        canvas.Children.Add(new WpfShapes.Ellipse
        {
            Width = 2 * radius,
            Height = 2 * radius,
            Stroke = track,
            StrokeThickness = stroke,
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(inset, inset, 0, 0)
        });

        if (fraction >= 0.999)
        {
            canvas.Children.Add(new WpfShapes.Ellipse
            {
                Width = 2 * radius,
                Height = 2 * radius,
                Stroke = tint,
                StrokeThickness = stroke,
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(inset, inset, 0, 0)
            });
            return canvas;
        }
        if (fraction <= 0) return canvas;

        var angle = 2 * Math.PI * fraction;
        var end = new Point(center + radius * Math.Sin(angle), center - radius * Math.Cos(angle));
        var geometry = new PathGeometry(new[]
        {
            new PathFigure(new Point(center, inset), new[]
            {
                new ArcSegment(end, new Size(radius, radius), fraction * 360, fraction > 0.5,
                    SweepDirection.Clockwise, true)
            }, false)
        });
        canvas.Children.Add(new WpfShapes.Path
        {
            Data = geometry,
            Stroke = tint,
            StrokeThickness = stroke,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round
        });
        return canvas;
    }

    // MARK: - Chart 1: Full-Axis Proportional Token & Cache Bar Chart (Never Stretched!)

    private FrameworkElement TrendChartCard(
        (List<string> Slots, List<TimelineSeriesPoint> Points, double BarWidth, int AxisStride) timeline,
        List<ModelBucket> allModelBucketsEver)
    {
        var selectedLabel = _selectedModelKey is { } key
            ? allModelBucketsEver.FirstOrDefault(bucket => bucket.Id == key)?.AgentName
            : null;

        var column = ViewKit.Column(12);
        var header = ViewKit.Row(0);
        var titles = ViewKit.Column(2);
        titles.Children.Add(ViewKit.Caption(
            (selectedLabel is { } label ? label + " · " : "")
            + (_timeRange == UsageTimeRange.Today ? "今日 24 小时 Token 与缓存分布" : "每日 Token 消耗与缓存命中趋势"),
            13.5, FontWeights.SemiBold, "TextPrimaryBrush"));
        titles.Children.Add(ViewKit.Caption("完整时间轴按比例分布 · 绿色为前缀缓存命中，越高越省额度", 11,
            FontWeights.Normal, "TextSecondaryBrush"));
        header.Children.Add(titles);
        header.Children.Add(ViewKit.Spacer());
        header.Children.Add(ChartLegendStrip());
        column.Children.Add(header);

        column.Children.Add(new UsageTrendChart
        {
            Slots = TimelineSlots(timeline),
            BarWidth = timeline.BarWidth,
            AxisStride = timeline.AxisStride,
            HourLabels = _timeRange == UsageTimeRange.Today
        });

        return Surface(column, 16);
    }

    private static List<UsageTrendChart.Slot> TimelineSlots(
        (List<string> Slots, List<TimelineSeriesPoint> Points, double BarWidth, int AxisStride) timeline)
    {
        var map = timeline.Points
            .GroupBy(point => point.Label)
            .ToDictionary(
                group => group.Key,
                group => new UsageTrendChart.Slot(
                    group.Key,
                    group.First(point => point.Category == "缓存命中").Tokens,
                    group.First(point => point.Category == "常规输入").Tokens,
                    group.First(point => point.Category == "输出与思考").Tokens));
        return timeline.Slots
            .Select(label => map.GetValueOrDefault(label, new UsageTrendChart.Slot(label, 0, 0, 0)))
            .ToList();
    }

    // MARK: - Chart 2: Full-Year (52-Week) Adaptive Edge-to-Edge Activity Heatmap Matrix

    private FrameworkElement ActivityHeatmapCard(HeatmapData matrix)
    {
        var column = ViewKit.Column(11);
        var header = ViewKit.Row(0);
        var titles = ViewKit.Column(2);
        titles.Children.Add(ViewKit.Caption($"全年 Token 活动点阵图（近 {matrix.TotalWeeks} 周）", 13.5,
            FontWeights.SemiBold, "TextPrimaryBrush"));

        _heatmapSubtitle = ViewKit.Caption(string.Empty, 11, FontWeights.Normal, "TextSecondaryBrush",
            monospacedDigits: true);
        titles.Children.Add(_heatmapSubtitle);
        UpdateHeatmapSubtitle();

        header.Children.Add(titles);
        header.Children.Add(ViewKit.Spacer());

        // Intensity Legend: 少 □□□□□ 多
        var legend = ViewKit.Row(4);
        legend.Children.Add(ViewKit.Caption("少", 10, FontWeights.Normal, "TextTertiaryBrush"));
        for (var level = 0; level <= 4; level++)
        {
            legend.Children.Add(new WpfShapes.Rectangle
            {
                Width = 10,
                Height = 10,
                RadiusX = 2.5,
                RadiusY = 2.5,
                Fill = HeatmapCellColor(level, isFuture: false)
            });
        }
        legend.Children.Add(ViewKit.Caption("多", 10, FontWeights.Normal, "TextTertiaryBrush"));
        legend.VerticalAlignment = VerticalAlignment.Center;
        header.Children.Add(legend);
        column.Children.Add(header);

        // Full-width adaptive 52-week matrix (GeometryReader with the same formulas).
        var chart = new UsageHeatmapChart
        {
            Columns = matrix.Columns,
            MonthLabels = matrix.MonthLabels,
            CellFill = cell => HeatmapCellColor(cell.Level, cell.IsFuture),
            CellToolTip = cell => cell.IsFuture
                ? null
                : $"{cell.DateString}：{FormatCompactTokens(cell.Metrics.TotalTokens)} tokens",
            HoveredChanged = cell =>
            {
                _hoveredHeatmapDay = cell;
                UpdateHeatmapSubtitle();
            }
        };
        _heatmapChart = chart;
        column.Children.Add(chart);

        return Surface(column, 16);
    }

    private void UpdateHeatmapSubtitle()
    {
        if (_heatmapSubtitle is null) return;
        if (_hoveredHeatmapDay is { } hovered)
        {
            _heatmapSubtitle.Text = Text.Format(CultureInfo.InvariantCulture,
                "{0} · 消耗 {1}（{2} 轮 · 缓存 {3:0}% · 估 {4}）",
                hovered.DateString,
                FormatCompactTokens(hovered.Metrics.TotalTokens),
                hovered.Metrics.CallCount,
                hovered.Metrics.CacheHitRate * 100,
                ModelPricingEstimator.FormatUSD(hovered.Metrics.EstimatedCostUSD));
            _heatmapSubtitle.Foreground = ViewKit.Brush("AppleBlueBrush");
        }
        else
        {
            _heatmapSubtitle.Text = _heatmap is { } matrix
                ? $"过去一年活跃 {matrix.ActiveDays} 天 · 悬停任意方格查看当日精确 Token、缓存率与估算费用"
                : string.Empty;
            _heatmapSubtitle.Foreground = ViewKit.Brush("TextSecondaryBrush");
        }
    }

    private Brush HeatmapCellColor(int level, bool isFuture)
    {
        var dark = ViewKit.IsDark;
        if (isFuture)
        {
            return Solid(dark ? Colors.White : Colors.Black, 0.025);
        }
        var green = ViewKit.Color("AppleGreenBrush");
        return level switch
        {
            0 => Solid(dark ? Colors.White : Colors.Black, dark ? 0.07 : 0.06),
            1 => Solid(green, dark ? 0.30 : 0.28),
            2 => Solid(green, dark ? 0.52 : 0.50),
            3 => Solid(green, dark ? 0.76 : 0.74),
            _ => Solid(green, 1)
        };
    }

    // MARK: - Chart 3 & Breakdown: Per-Model Token, Cost & Cache Hit Rate

    private FrameworkElement ModelComparisonCard(List<ModelBucket> buckets)
    {
        var topModels = buckets.Take(8).ToList();
        var maxTokens = Math.Max(1, topModels.Count > 0 ? topModels.Max(bucket => bucket.Metrics.TotalTokens) : 1);

        var column = ViewKit.Column(14);
        var header = ViewKit.Row(0);
        var titles = ViewKit.Column(2);
        titles.Children.Add(ViewKit.Caption(
            _selectedModelKey == null ? "各模型用量、估算费用与缓存命中率" : "单模型详细账单",
            13.5, FontWeights.SemiBold, "TextPrimaryBrush"));
        titles.Children.Add(ViewKit.Caption(
            _selectedModelKey == null
                ? "悬停左侧模型头像查看全称 · 点击任意柱条或明细行可单独透视"
                : "再次点击顶部「全部模型」可返回总览",
            11, FontWeights.Normal, "TextSecondaryBrush"));
        header.Children.Add(titles);
        header.Children.Add(ViewKit.Spacer());
        header.Children.Add(ViewKit.Caption($"共 {buckets.Count} 个型号", 11, FontWeights.Normal,
            "TextTertiaryBrush", monospacedDigits: true));
        column.Children.Add(header);

        if (topModels.Count > 0 && _selectedModelKey == null)
        {
            var bars = ViewKit.Column(14);
            foreach (var bucket in topModels)
            {
                bars.Children.Add(ModelAvatarBarRow(bucket, maxTokens));
            }

            // Clean horizontal scale ticks aligned with bar track
            var ticks = ScaleTicks(maxTokens, lead: 28, trail: 54);
            ticks.Margin = new Thickness(0, 2, 0, 0);
            bars.Children.Add(ticks);
            column.Children.Add(new Border { Padding = new Thickness(0, 6, 0, 6), Child = bars });
        }

        column.Children.Add(new WpfShapes.Rectangle { Style = ViewKit.Resource<Style>("HairlineSeparator") });

        var rows = ViewKit.Column(8);
        foreach (var bucket in buckets)
        {
            rows.Children.Add(ModelDetailRow(bucket));
        }
        column.Children.Add(rows);

        return Surface(column, 16);
    }

    private FrameworkElement ModelAvatarBarRow(ModelBucket bucket, int maxTokens)
    {
        var total = Math.Max(0, bucket.Metrics.TotalTokens);
        var overallRatio = Math.Min(1.0, Math.Max(0.02, (double)total / Math.Max(1, maxTokens)));
        var denominator = Math.Max(1, bucket.Metrics.CacheReadTokens + bucket.Metrics.UncachedInputTokens + bucket.Metrics.OutputTokens);
        var cacheShare = (double)bucket.Metrics.CacheReadTokens / denominator;
        var uncachedShare = (double)bucket.Metrics.UncachedInputTokens / denominator;
        var cachePct = Text.Format(CultureInfo.InvariantCulture, "{0:0}%", bucket.Metrics.CacheHitRate * 100);
        var tooltipText = $"{bucket.AgentName} · {bucket.ModelDisplayName}（总 {FormatCompactTokens(total)} · 缓存 {cachePct}）";

        // HStack(spacing: 12) { avatar; GeometryReader bar; tokens } — the star column stands in for
        // the greedy GeometryReader.
        var row = new Grid();
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var avatar = new ModelBrandAvatarView(bucket.Agent, bucket.AgentName, 28)
        {
            Margin = new Thickness(0, 0, 12, 0),
            VerticalAlignment = VerticalAlignment.Center,
            ToolTip = tooltipText
        };
        Grid.SetColumn(avatar, 0);
        row.Children.Add(avatar);

        // Spacious proportional stacked horizontal bar
        var bar = StackedBar(cacheShare, uncachedShare, overallRatio, barHeight: 14, hostHeight: 24);
        bar.Margin = new Thickness(0, 0, 12, 0);
        bar.ToolTip = tooltipText;
        Grid.SetColumn(bar, 1);
        row.Children.Add(bar);

        var tokens = ViewKit.Caption(FormatCompactTokens(total), 11.5, FontWeights.SemiBold,
            "TextSecondaryBrush", monospacedDigits: true);
        tokens.Width = 54;
        tokens.TextAlignment = TextAlignment.Right;
        tokens.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(tokens, 2);
        row.Children.Add(tokens);

        return PillButton(row, 0, new Thickness(0), () => SelectModel(bucket.Id));
    }

    private FrameworkElement ModelDetailRow(ModelBucket bucket)
    {
        var rate = bucket.Metrics.CacheHitRate;
        var tint = CacheRateColor(rate);
        var isFocused = _selectedModelKey == bucket.Id;

        var row = ViewKit.Row(12);
        row.Children.Add(new ModelBrandAvatarView(bucket.Agent, bucket.AgentName, 28));

        var labels = ViewKit.Column(2);
        var headline = ViewKit.Row(6);
        headline.Children.Add(ViewKit.Caption(bucket.AgentName, 12.5, FontWeights.SemiBold, "TextPrimaryBrush"));
        var modelName = ViewKit.Caption(bucket.ModelDisplayName, 11, FontWeights.Normal, "TextSecondaryBrush");
        modelName.FontFamily = new FontFamily("Consolas"); // design: .monospaced
        headline.Children.Add(modelName);
        if (bucket.IsFreePool)
        {
            headline.Children.Add(new Border
            {
                Background = Solid(ViewKit.Color("AppleGreenBrush"), 0.13),
                CornerRadius = new CornerRadius(7),
                Padding = new Thickness(5, 1, 5, 1),
                VerticalAlignment = VerticalAlignment.Center,
                Child = ViewKit.Caption("免费", 9.5, FontWeights.Medium, "AppleGreenBrush")
            });
        }
        labels.Children.Add(headline);

        var thinking = bucket.Metrics.ThinkingTokens > 0
            ? $"（思考 {FormatCompactTokens(bucket.Metrics.ThinkingTokens)}）"
            : string.Empty;
        labels.Children.Add(ViewKit.Caption(
            $"{bucket.Metrics.CallCount} 轮 · 常规输入 {FormatCompactTokens(bucket.Metrics.UncachedInputTokens)} · 缓存命中 {FormatCompactTokens(bucket.Metrics.CacheReadTokens)} · 输出 {FormatCompactTokens(bucket.Metrics.OutputTokens)}{thinking}",
            10.5, FontWeights.Normal, "TextTertiaryBrush", monospacedDigits: true));
        row.Children.Add(labels);

        row.Children.Add(ViewKit.Spacer());

        // Cache Hit Rate Progress Bar
        var cacheHeader = ViewKit.Row(4);
        cacheHeader.Width = 72;
        cacheHeader.Children.Add(ViewKit.Caption("缓存", 10, FontWeights.Normal, "TextTertiaryBrush"));
        var rateText = ViewKit.Caption(Text.Format(CultureInfo.InvariantCulture, "{0:0}%", rate * 100),
            11.5, FontWeights.SemiBold, "TextPrimaryBrush", monospacedDigits: true);
        rateText.Foreground = tint;
        cacheHeader.Children.Add(rateText);
        var cacheColumn = ViewKit.Column(3);
        cacheColumn.Width = 72;
        cacheHeader.HorizontalAlignment = HorizontalAlignment.Right;
        cacheColumn.Children.Add(cacheHeader);
        var cacheBar = MiniProgressBar(rate, width: 72, height: 5, tint);
        cacheColumn.Children.Add(cacheBar);
        cacheColumn.HorizontalAlignment = HorizontalAlignment.Right;
        row.Children.Add(cacheColumn);

        // Estimated Cost Column
        var costText = ViewKit.Caption(
            ModelPricingEstimator.FormatUSD(bucket.Metrics.EstimatedCostUSD, isFreeOnly: bucket.IsFreePool),
            12, FontWeights.SemiBold, "TextPrimaryBrush", monospacedDigits: true);
        costText.TextAlignment = TextAlignment.Right;
        costText.Foreground = bucket.IsFreePool ? ViewKit.Brush("AppleGreenBrush") : ViewKit.Brush("TextPrimaryBrush");
        var costColumn = ViewKit.Column(1);
        costColumn.Children.Add(costText);
        var costLabel = ViewKit.Caption(bucket.IsFreePool ? "免费池" : "估算", 9.5, FontWeights.Normal,
            "TextTertiaryBrush");
        costLabel.TextAlignment = TextAlignment.Right;
        costColumn.Children.Add(costLabel);
        costColumn.Width = 58;
        costColumn.HorizontalAlignment = HorizontalAlignment.Right;
        row.Children.Add(costColumn);

        var totalText = ViewKit.Caption(FormatCompactTokens(bucket.Metrics.TotalTokens), 13.5, FontWeights.Bold,
            "TextPrimaryBrush", monospacedDigits: true);
        totalText.TextAlignment = TextAlignment.Right;
        var totalColumn = ViewKit.Column(1);
        totalColumn.Children.Add(totalText);
        var totalLabel = ViewKit.Caption("总计", 9.5, FontWeights.Normal, "TextTertiaryBrush");
        totalLabel.TextAlignment = TextAlignment.Right;
        totalColumn.Children.Add(totalLabel);
        totalColumn.Width = 60;
        totalColumn.HorizontalAlignment = HorizontalAlignment.Right;
        row.Children.Add(totalColumn);

        return PillButton(row, 11, new Thickness(12, 9, 12, 9), () =>
            {
                _selectedModelKey = isFocused ? null : bucket.Id;
                Update();
            },
            fill: isFocused
                ? ViewKit.Brush("SidebarRowSelectedFillBrush")
                : Solid(ViewKit.Color("SubtlePillFillBrush"), 0.55));
    }

    // MARK: - By-Room Charts & Breakdown

    private FrameworkElement RoomRankingChartCard(List<RoomBucket> roomBuckets)
    {
        var topRooms = roomBuckets.Take(7).ToList();
        var maxTokens = Math.Max(1, topRooms.Count > 0 ? topRooms.Max(bucket => bucket.Metrics.TotalTokens) : 1);

        var column = ViewKit.Column(14);
        var header = ViewKit.Row(0);
        var titles = ViewKit.Column(2);
        titles.Children.Add(ViewKit.Caption("任务群 Token 消耗排行", 13.5, FontWeights.SemiBold, "TextPrimaryBrush"));
        titles.Children.Add(ViewKit.Caption("定位最耗 Token 的长对话 · 悬停查看明细，点击柱条可直接跳回对应任务群", 11,
            FontWeights.Normal, "TextSecondaryBrush"));
        header.Children.Add(titles);
        header.Children.Add(ViewKit.Spacer());
        header.Children.Add(ChartLegendStrip());
        column.Children.Add(header);

        if (topRooms.Count > 0)
        {
            var bars = ViewKit.Column(14);
            foreach (var bucket in topRooms)
            {
                bars.Children.Add(RoomBarRow(bucket, maxTokens));
            }

            // Clean horizontal scale ticks aligned with bar track
            var ticks = ScaleTicks(maxTokens, lead: 124, trail: 56);
            ticks.Margin = new Thickness(0, 2, 0, 0);
            bars.Children.Add(ticks);

            column.Children.Add(new Border { Padding = new Thickness(0, 6, 0, 6), Child = bars });
        }

        return Surface(column, 16);
    }

    private FrameworkElement RoomBarRow(RoomBucket bucket, int maxTokens)
    {
        var total = Math.Max(0, bucket.Metrics.TotalTokens);
        var overallRatio = Math.Min(1.0, Math.Max(0.02, (double)total / Math.Max(1, maxTokens)));
        var denominator = Math.Max(1, bucket.Metrics.CacheReadTokens + bucket.Metrics.UncachedInputTokens + bucket.Metrics.OutputTokens);
        var cacheShare = (double)bucket.Metrics.CacheReadTokens / denominator;
        var uncachedShare = (double)bucket.Metrics.UncachedInputTokens / denominator;
        var cachePct = Text.Format(CultureInfo.InvariantCulture, "{0:0}%", bucket.Metrics.CacheHitRate * 100);
        var tooltipText = $"{bucket.Title}（总 {FormatCompactTokens(total)} · {bucket.Metrics.CallCount} 轮 · 缓存 {cachePct}）";

        var row = new Grid();
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var title = ViewKit.Caption(bucket.Title, 12, FontWeights.Medium,
            bucket.RoomExists ? "TextPrimaryBrush" : "TextTertiaryBrush");
        title.Width = 124;
        title.Margin = new Thickness(0, 0, 12, 0);
        title.VerticalAlignment = VerticalAlignment.Center;
        title.ToolTip = tooltipText;
        Grid.SetColumn(title, 0);
        row.Children.Add(title);

        var bar = StackedBar(cacheShare, uncachedShare, overallRatio, barHeight: 12, hostHeight: 24);
        bar.Margin = new Thickness(0, 0, 12, 0);
        bar.ToolTip = tooltipText;
        Grid.SetColumn(bar, 1);
        row.Children.Add(bar);

        var tokens = ViewKit.Caption(FormatCompactTokens(total), 11.5, FontWeights.SemiBold,
            "TextSecondaryBrush", monospacedDigits: true);
        tokens.Width = 56;
        tokens.TextAlignment = TextAlignment.Right;
        tokens.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(tokens, 2);
        row.Children.Add(tokens);

        var button = PillButton(row, 0, new Thickness(0), () =>
        {
            if (bucket.RoomExists) _onJumpToRoom(bucket.Id);
        });
        button.IsEnabled = bucket.RoomExists;
        return button;
    }

    private FrameworkElement RoomBreakdownListCard(List<RoomBucket> roomBuckets)
    {
        var column = ViewKit.Column(10);
        var header = ViewKit.Row(0);
        header.Children.Add(ViewKit.Caption($"各对话明细（{roomBuckets.Count} 个任务群）", 13.5, FontWeights.SemiBold,
            "TextPrimaryBrush"));
        header.Children.Add(ViewKit.Spacer());
        column.Children.Add(header);

        var rows = ViewKit.Column(8);
        foreach (var bucket in roomBuckets)
        {
            var rate = bucket.Metrics.CacheHitRate;
            var tint = CacheRateColor(rate);
            var cachePct = Text.Format(CultureInfo.InvariantCulture, "{0:0}%", rate * 100);

            var row = ViewKit.Row(12);
            var labels = ViewKit.Column(2.5);
            var headline = ViewKit.Row(6);
            headline.Children.Add(ViewKit.Caption(bucket.Title, 13, FontWeights.SemiBold, "TextPrimaryBrush"));
            if (!bucket.RoomExists)
            {
                headline.Children.Add(new Border
                {
                    Background = ViewKit.Brush("SubtlePillFillBrush"),
                    CornerRadius = new CornerRadius(7),
                    Padding = new Thickness(5, 1, 5, 1),
                    VerticalAlignment = VerticalAlignment.Center,
                    Child = ViewKit.Caption("已删除", 9.5, FontWeights.Normal, "TextTertiaryBrush")
                });
            }
            labels.Children.Add(headline);
            labels.Children.Add(ViewKit.Caption(
                $"{bucket.Metrics.CallCount} 轮 · 常规输入 {FormatCompactTokens(bucket.Metrics.UncachedInputTokens)} · 缓存命中 {FormatCompactTokens(bucket.Metrics.CacheReadTokens)} · 输出 {FormatCompactTokens(bucket.Metrics.OutputTokens)}",
                10.5, FontWeights.Normal, "TextTertiaryBrush", monospacedDigits: true));
            row.Children.Add(labels);

            row.Children.Add(ViewKit.Spacer());

            var cacheText = ViewKit.Caption($"缓存 {cachePct}", 11, FontWeights.SemiBold, "TextPrimaryBrush",
                monospacedDigits: true);
            cacheText.Foreground = tint;
            cacheText.TextAlignment = TextAlignment.Right;
            cacheText.Width = 68;
            var cacheColumn = ViewKit.Column(3);
            cacheColumn.Width = 68;
            cacheColumn.Children.Add(cacheText);
            cacheColumn.Children.Add(MiniProgressBar(rate, width: 68, height: 5, tint));
            cacheColumn.HorizontalAlignment = HorizontalAlignment.Right;
            row.Children.Add(cacheColumn);

            var cost = ViewKit.Caption(
                ModelPricingEstimator.FormatUSD(bucket.Metrics.EstimatedCostUSD,
                    isFreeOnly: bucket.Metrics.FreeCallCount == bucket.Metrics.CallCount),
                11.5, FontWeights.SemiBold, "TextSecondaryBrush", monospacedDigits: true);
            cost.Width = 54;
            cost.TextAlignment = TextAlignment.Right;
            row.Children.Add(cost);

            var tokens = ViewKit.Caption(FormatCompactTokens(bucket.Metrics.TotalTokens), 13.5, FontWeights.Bold,
                "TextPrimaryBrush", monospacedDigits: true);
            tokens.Width = 58;
            tokens.TextAlignment = TextAlignment.Right;
            row.Children.Add(tokens);

            if (bucket.RoomExists)
            {
                row.Children.Add(PillButton(ViewKit.Caption("打开", 11, FontWeights.Medium, "AppleBlueBrush"),
                    9, new Thickness(9, 4, 9, 4), () => _onJumpToRoom(bucket.Id),
                    fill: Solid(ViewKit.Color("AppleBlueBrush"), 0.12)));
            }

            rows.Children.Add(new Border
            {
                Background = Solid(ViewKit.Color("SubtlePillFillBrush"), 0.55),
                CornerRadius = new CornerRadius(11),
                Padding = new Thickness(12, 10, 12, 10),
                Child = row
            });
        }
        column.Children.Add(rows);

        return Surface(column, 16);
    }

    // MARK: - Empty States & Legend Helpers

    private FrameworkElement FilteredEmptyBanner()
    {
        var column = ViewKit.Column(10);
        var headline = ViewKit.Caption("该筛选条件下暂无用量记录", 14, FontWeights.SemiBold, "TextPrimaryBrush");
        headline.HorizontalAlignment = HorizontalAlignment.Center;
        column.Children.Add(headline);
        var subline = ViewKit.Caption("可以切回「全部模型」或放大右上角的时间范围查看历史数据。", 12,
            FontWeights.Normal, "TextSecondaryBrush");
        subline.HorizontalAlignment = HorizontalAlignment.Center;
        column.Children.Add(subline);
        if (_selectedModelKey != null)
        {
            column.Children.Add(PillButton(ViewKit.Caption("查看全部模型", 12, FontWeights.Normal, "TextPrimaryBrush"),
                9, new Thickness(10, 4, 10, 4), () => SelectModel(null),
                fill: ViewKit.Brush("SubtlePillFillBrush"),
                hoverFill: ViewKit.Brush("SidebarRowSelectedFillBrush")));
        }
        column.HorizontalAlignment = HorizontalAlignment.Center;

        var surface = Surface(column, 28);
        surface.HorizontalAlignment = HorizontalAlignment.Stretch;
        return surface;
    }

    private FrameworkElement EmptyStateCard()
    {
        var column = ViewKit.Column(12);
        var icon = ViewKit.Icon("chart.bar.xaxis", 32, "TextTertiaryBrush");
        icon.HorizontalAlignment = HorizontalAlignment.Center;
        column.Children.Add(icon);

        var headline = ViewKit.Caption("暂无当前时段的用量记录", 15, FontWeights.SemiBold, "TextPrimaryBrush");
        headline.HorizontalAlignment = HorizontalAlignment.Center;
        column.Children.Add(headline);

        var body = ViewKit.Body("发送任意对话后，CrackCrew 会自动采集 Neon、GPT 6.2、DeepSeek 及免费池的真实 Token 消耗、估算费用与前缀缓存命中率。",
            12.5, FontWeights.Normal, "TextSecondaryBrush", TextAlignment.Center);
        body.MaxWidth = 420;
        body.HorizontalAlignment = HorizontalAlignment.Center;
        column.Children.Add(body);

        var back = PillButton(ViewKit.Caption("返回群聊", 12.5, FontWeights.Medium, "TextPrimaryBrush"),
            999, new Thickness(16, 7, 16, 7), () => _onClose(),
            fill: ViewKit.Brush("UserBubbleBlueBrush"));
        if (back.Content is TextBlock face) face.Foreground = Brushes.White; // .foregroundColor(.white)
        back.Margin = new Thickness(0, 4, 0, 0);
        back.HorizontalAlignment = HorizontalAlignment.Center;
        column.Children.Add(back);

        // `.frame(maxWidth: 520)` — the card stretches up to 520pt with its content centered inside.
        var host = new Grid { MaxWidth = 520, HorizontalAlignment = HorizontalAlignment.Center };
        host.Children.Add(Surface(column, 32, cornerRadius: 18));
        return host;
    }

    private static FrameworkElement ChartLegendStrip()
    {
        var row = ViewKit.Row(10);
        row.Children.Add(LegendDot(ViewKit.Brush("AppleGreenBrush"), "缓存命中"));
        row.Children.Add(LegendDot(ViewKit.Brush("AppleBlueBrush"), "常规输入"));
        row.Children.Add(LegendDot(Solid(Color.FromRgb(0xA8, 0x66, 0xF5), 1), "输出与思考")); // Color(red: 0.66, green: 0.40, blue: 0.96)
        return row;
    }

    private static FrameworkElement LegendDot(Brush color, string label)
    {
        var row = ViewKit.Row(4);
        row.Children.Add(new WpfShapes.Ellipse { Width = 6.5, Height = 6.5, Fill = color });
        row.Children.Add(ViewKit.Caption(label, 10.5, FontWeights.Normal, "TextSecondaryBrush"));
        return row;
    }

    private Brush CacheRateColor(double rate)
    {
        if (rate >= 0.45) return ViewKit.Brush("AppleGreenBrush");
        if (rate >= 0.15) return ViewKit.Brush("AppleBlueBrush");
        return ViewKit.Brush("AppleOrangeBrush");
    }

    // MARK: - Clear-Usage Confirmation (the SwiftUI `.alert`)

    private void ShowClearConfirm()
    {
        var owner = Window.GetWindow(this);
        var dialog = new Window
        {
            Title = "清空全部用量记录？",
            WindowStyle = WindowStyle.None,
            ResizeMode = ResizeMode.NoResize,
            ShowInTaskbar = false,
            WindowStartupLocation = owner is null ? WindowStartupLocation.CenterScreen : WindowStartupLocation.CenterOwner,
            SizeToContent = SizeToContent.Height,
            Width = 420,
            Background = ViewKit.Brush("SheetBackgroundBrush")
        };

        var column = ViewKit.Column(14);
        column.Children.Add(ViewKit.Caption("清空全部用量记录？", 14, FontWeights.SemiBold, "TextPrimaryBrush"));
        column.Children.Add(ViewKit.Body("仅清空统计账本（usage.json），不会删除你的任务群聊和工作区文件。", 12.5,
            FontWeights.Normal, "TextSecondaryBrush"));

        var buttons = ViewKit.Row(8);
        var cancel = PillButton(ViewKit.Caption("取消", 12.5, FontWeights.Medium, "TextPrimaryBrush"),
            9, new Thickness(14, 6, 14, 6), dialog.Close,
            fill: ViewKit.Brush("SubtlePillFillBrush"));
        cancel.IsCancel = true;
        buttons.Children.Add(ViewKit.Spacer());
        buttons.Children.Add(cancel);
        var clearFace = ViewKit.Caption("清空", 12.5, FontWeights.Medium, "TextPrimaryBrush");
        clearFace.Foreground = Brushes.White;
        buttons.Children.Add(PillButton(clearFace, 9, new Thickness(14, 6, 14, 6), () =>
            {
                _selectedModelKey = null;
                Store.ClearUsageLedger();
                dialog.Close();
            },
            fill: ViewKit.Brush("AppleRedBrush")));
        column.Children.Add(buttons);

        dialog.Content = new Border
        {
            Padding = new Thickness(20),
            Child = column,
            Effect = new DropShadowEffect
            {
                BlurRadius = 18, ShadowDepth = 6, Direction = 270, Opacity = 0.35, Color = Colors.Black
            }
        };
        if (owner is not null) dialog.Owner = owner;
        dialog.ShowDialog();
        Update();
    }

    // MARK: - Shared Widget Helpers

    /// `adaptiveChatSurface(cornerRadius:)` — the ChatSurface style with the Swift corner radius.
    /// The KPI cards pass 108 (`minHeight:maxHeight: 108` in Swift); WPF cannot compress VStack
    /// spacing the way SwiftUI does to fit, so the card may run a few points taller instead of
    /// clipping the footnote line.
    private static Border Surface(FrameworkElement content, double padding, double? height = null,
        double cornerRadius = 16)
    {
        var surface = new Border
        {
            Style = ViewKit.Resource<Style>("ChatSurface"),
            CornerRadius = new CornerRadius(cornerRadius),
            Padding = new Thickness(padding, padding, padding, padding),
            Child = content
        };
        if (height is { } fixedHeight) surface.MinHeight = fixedHeight;
        return surface;
    }

    /// A glass capsule button (`liquidGlassCapsule(interactive: true)`): glass material, glass rim,
    /// the capsule shadow and a hover wash.
    private static Button GlassCapsuleButton(Thickness padding, Action onClick, FrameworkElement? content = null,
        string? toolTip = null)
    {
        var button = new Button
        {
            Content = content,
            Padding = padding,
            Cursor = Cursors.Hand,
            Focusable = false,
            ToolTip = toolTip
        };

        var root = new FrameworkElementFactory(typeof(Border), "Root");
        root.SetValue(Border.CornerRadiusProperty, new CornerRadius(15));
        root.SetResourceReference(Border.BackgroundProperty, "GlassMaterialBrush");
        root.SetResourceReference(Border.BorderBrushProperty, "GlassRimBrush");
        root.SetValue(Border.BorderThicknessProperty, new Thickness(0.5));
        root.SetValue(Border.PaddingProperty, new TemplateBindingExtension(Button.PaddingProperty));
        root.SetValue(Border.EffectProperty, new DropShadowEffect
        {
            BlurRadius = 10, ShadowDepth = 4, Direction = 270, Opacity = 0.5, Color = Colors.Black
        });
        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetValue(ContentPresenter.ContentProperty, new TemplateBindingExtension(Button.ContentProperty));
        root.AppendChild(presenter);

        var template = new ControlTemplate(typeof(Button)) { VisualTree = root };
        var hover = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
        hover.Setters.Add(new Setter(UIElement.OpacityProperty, 0.82));
        template.Triggers.Add(hover);
        var pressed = new Trigger { Property = Button.IsPressedProperty, Value = true };
        pressed.Setters.Add(new Setter(UIElement.OpacityProperty, 0.7));
        template.Triggers.Add(pressed);
        button.Template = template;
        button.Click += (_, _) => onClick();
        return button;
    }

    /// `Button(label).buttonStyle(.plain)` with an explicit capsule fill and an optional hover wash.
    private static Button PillButton(FrameworkElement content, double cornerRadius, Thickness padding, Action onClick,
        Brush? fill = null, Brush? hoverFill = null, string? toolTip = null)
    {
        var button = new Button
        {
            Content = content,
            Padding = padding,
            BorderThickness = new Thickness(0), // buttonStyle(.plain): no chrome unless a fill is given
            Cursor = Cursors.Hand,
            Focusable = false,
            ToolTip = toolTip
        };

        var root = new FrameworkElementFactory(typeof(Border), "Root");
        root.SetValue(Border.CornerRadiusProperty, new CornerRadius(cornerRadius));
        if (fill is not null) root.SetValue(Border.BackgroundProperty, fill);
        root.SetValue(Border.PaddingProperty, new TemplateBindingExtension(Button.PaddingProperty));
        root.SetValue(Border.BorderThicknessProperty, new TemplateBindingExtension(Button.BorderThicknessProperty));
        root.SetValue(Border.BorderBrushProperty, new TemplateBindingExtension(Button.BorderBrushProperty));
        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetValue(ContentPresenter.ContentProperty, new TemplateBindingExtension(Button.ContentProperty));
        root.AppendChild(presenter);

        var template = new ControlTemplate(typeof(Button)) { VisualTree = root };
        if (hoverFill is not null)
        {
            var hover = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
            hover.Setters.Add(new Setter(Border.BackgroundProperty, hoverFill, "Root"));
            template.Triggers.Add(hover);
        }
        var pressed = new Trigger { Property = Button.IsPressedProperty, Value = true };
        pressed.Setters.Add(new Setter(UIElement.OpacityProperty, 0.8));
        template.Triggers.Add(pressed);
        var disabled = new Trigger { Property = UIElement.IsEnabledProperty, Value = false };
        disabled.Setters.Add(new Setter(UIElement.OpacityProperty, 0.45));
        template.Triggers.Add(disabled);
        button.Template = template;
        button.Click += (_, _) => onClick();
        return button;
    }

    /// The proportional stacked capsule bar of the model/room rows: a track capsule with clipped
    /// green/blue/purple segments (Swift `ZStack` + `.clipShape(Capsule())` in a GeometryReader).
    private static FrameworkElement StackedBar(double cacheShare, double uncachedShare, double ratio,
        double barHeight, double hostHeight)
    {
        var track = ViewKit.Brush("SubtlePillFillBrush");
        if (track is SolidColorBrush trackSolid)
        {
            var faded = trackSolid.Clone();
            faded.Opacity = 0.65; // GlassTheme.subtlePillFill(scheme).opacity(0.65)
            track = faded;
        }

        var host = new Grid { Height = hostHeight, VerticalAlignment = VerticalAlignment.Center };
        host.Children.Add(new Border
        {
            Background = track,
            CornerRadius = new CornerRadius(barHeight / 2),
            Height = barHeight,
            VerticalAlignment = VerticalAlignment.Center
        });

        var segments = new Grid { Height = barHeight, VerticalAlignment = VerticalAlignment.Center };
        var clipBox = new Border { Child = segments };
        clipBox.SizeChanged += (_, _) =>
        {
            // `.clipShape(Capsule())`: round the segment strip off at both ends.
            clipBox.Clip = clipBox.ActualWidth > 0
                ? new RectangleGeometry(new Rect(0, 0, clipBox.ActualWidth, barHeight), barHeight / 2, barHeight / 2)
                : null;
            LayoutSegments(segments, clipBox.ActualWidth, cacheShare, uncachedShare, ratio);
        };
        host.Children.Add(clipBox);
        return host;
    }

    private static void LayoutSegments(Grid segments, double trackWidth, double cacheShare, double uncachedShare,
        double ratio)
    {
        segments.Children.Clear();
        segments.ColumnDefinitions.Clear();
        if (trackWidth <= 0 || ratio <= 0) return;

        var filledWidth = Math.Max(8, trackWidth * ratio);
        var cacheWidth = filledWidth * cacheShare;
        var uncachedWidth = filledWidth * uncachedShare;
        var outputWidth = Math.Max(0, filledWidth - cacheWidth - uncachedWidth);
        var rest = Math.Max(0, trackWidth - filledWidth);

        var definitions = new (double Width, Brush? Fill)[]
        {
            (cacheWidth, cacheWidth > 0.5 ? ViewKit.Brush("AppleGreenBrush") : null),
            (uncachedWidth, uncachedWidth > 0.5 ? ViewKit.Brush("AppleBlueBrush") : null),
            (outputWidth, outputWidth > 0.5 ? Solid(Color.FromRgb(0xA8, 0x66, 0xF5), 1) : null),
            (rest, null)
        };
        foreach (var (width, segmentFill) in definitions)
        {
            var index = segments.ColumnDefinitions.Count;
            segments.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(width, GridUnitType.Star) });
            if (segmentFill is null) continue;
            var rectangle = new WpfShapes.Rectangle { Fill = segmentFill };
            Grid.SetColumn(rectangle, index);
            segments.Children.Add(rectangle);
        }
    }

    /// The 0 / mid / max tick row under the horizontal bar stacks: `[lead] 0 ··· mid ··· max [trail]`
    /// built on a star Grid — the Swift HStack spreads the labels with two `Spacer()` across the bar
    /// track, and the star column reproduces that spread deterministically.
    private static FrameworkElement ScaleTicks(int maxTokens, double lead, double trail)
    {
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(lead) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(trail) });

        var zero = ViewKit.Caption("0", 9.5, FontWeights.Normal, "TextTertiaryBrush", monospacedDigits: true);
        zero.Margin = new Thickness(12, 0, 0, 0);
        Grid.SetColumn(zero, 0);
        grid.Children.Add(zero);

        var spread = new Grid();
        spread.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        spread.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        spread.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var mid = ViewKit.Caption(FormatCompactTokens(maxTokens / 2), 9.5, FontWeights.Normal,
            "TextTertiaryBrush", monospacedDigits: true);
        mid.HorizontalAlignment = HorizontalAlignment.Center;
        Grid.SetColumn(mid, 1);
        spread.Children.Add(mid);
        Grid.SetColumn(spread, 1);
        grid.Children.Add(spread);

        var max = ViewKit.Caption(FormatCompactTokens(maxTokens), 9.5, FontWeights.Normal,
            "TextTertiaryBrush", monospacedDigits: true);
        max.Margin = new Thickness(0, 0, 12, 0);
        Grid.SetColumn(max, 2);
        grid.Children.Add(max);

        return grid;
    }

    /// The 72/68pt cache-hit capsule (`Capsule().fill(tint)` at `width * rate`).
    private static FrameworkElement MiniProgressBar(double rate, double width, double height, Brush tint)
    {
        var host = new Grid { Width = width, Height = height };
        host.Children.Add(new Border
        {
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            CornerRadius = new CornerRadius(height / 2)
        });
        var fillWidth = Math.Min(width, Math.Max(rate > 0 ? 4 : 0, width * rate));
        host.Children.Add(new Border
        {
            Background = tint,
            CornerRadius = new CornerRadius(height / 2),
            Width = fillWidth,
            HorizontalAlignment = HorizontalAlignment.Left
        });
        return host;
    }

    /// `color.opacity(amount)` — multiplies the existing alpha, like the SwiftUI modifier.
    private static SolidColorBrush Solid(Color color, double opacity)
        => new(Color.FromArgb((byte)Math.Round(color.A * opacity), color.R, color.G, color.B));

    // MARK: - Aggregations (Swift computed properties, same formulas)

    /// Pre-populated full X-axis slots so even 1 single hour/day renders with crisp proportional bar width!
    private (List<string> Slots, List<TimelineSeriesPoint> Points, double BarWidth, int AxisStride) TimelineData(
        List<UsageLedgerEntry> entries)
    {
        var todayStart = Dates.Now.StartOfDay();

        if (_timeRange == UsageTimeRange.Today)
        {
            var grouped = entries
                .GroupBy(entry => entry.Timestamp.Hour)
                .ToDictionary(group => group.Key, group => group.ToList());
            var slots = new List<string>();
            var points = new List<TimelineSeriesPoint>();
            for (var hour = 0; hour < 24; hour++)
            {
                var label = Text.Format(CultureInfo.InvariantCulture, "{0:00}", hour);
                slots.Add(label);
                var metrics = new AggregateMetrics(grouped.GetValueOrDefault(hour) ?? []);
                points.Add(new TimelineSeriesPoint(todayStart.AddHours(hour), label, "缓存命中", metrics.CacheReadTokens));
                points.Add(new TimelineSeriesPoint(todayStart.AddHours(hour), label, "常规输入", metrics.UncachedInputTokens));
                points.Add(new TimelineSeriesPoint(todayStart.AddHours(hour), label, "输出与思考", metrics.OutputTokens));
            }
            return (slots, points, 12, 3);
        }

        DateTimeOffset startDay;
        if (_timeRange == UsageTimeRange.Last7Days)
        {
            startDay = todayStart.AddDays(-6);
        }
        else
        {
            var earliest = entries.Count > 0 ? entries.Min(entry => entry.Timestamp.StartOfDay()) : todayStart;
            var minSpanStart = todayStart.AddDays(-13);
            startDay = earliest < minSpanStart ? earliest : minSpanStart;
        }

        var byDay = entries
            .GroupBy(entry => entry.Timestamp.StartOfDay())
            .ToDictionary(group => group.Key, group => group.ToList());

        var daySlots = new List<string>();
        var dayPoints = new List<TimelineSeriesPoint>();
        var cursor = startDay;
        var guardCount = 0;
        while (cursor <= todayStart && guardCount < 90)
        {
            var label = Text.Format(CultureInfo.InvariantCulture, "{0}/{1}", cursor.Month, cursor.Day);
            daySlots.Add(label);
            var metrics = new AggregateMetrics(byDay.GetValueOrDefault(cursor) ?? []);
            dayPoints.Add(new TimelineSeriesPoint(cursor, label, "缓存命中", metrics.CacheReadTokens));
            dayPoints.Add(new TimelineSeriesPoint(cursor, label, "常规输入", metrics.UncachedInputTokens));
            dayPoints.Add(new TimelineSeriesPoint(cursor, label, "输出与思考", metrics.OutputTokens));
            cursor = cursor.AddDays(1);
            guardCount += 1;
        }

        var barWidth = daySlots.Count <= 7 ? 24.0 : daySlots.Count <= 16 ? 16.0 : 10.0;
        var stride = daySlots.Count <= 10 ? 1 : daySlots.Count <= 20 ? 2 : Math.Max(3, daySlots.Count / 10);
        return (daySlots, dayPoints, barWidth, stride);
    }

    /// 52-week (full 1-year) GitHub / QuotaView-style daily Token Activity Heatmap matrix.
    private HeatmapData HeatmapMatrix(List<UsageLedgerEntry> entries)
    {
        var today = Dates.Now.StartOfDay();
        const int weeksCount = 52;

        // Align end of grid to the Sunday of the current week (Monday = 0 .. Sunday = 6)
        var weekdaySun1 = (int)today.DayOfWeek + 1; // 1=Sun, 2=Mon ... 7=Sat
        var monBasedIndex = (weekdaySun1 + 5) % 7;
        var currentMonday = today.AddDays(-monBasedIndex);
        var firstMonday = currentMonday.AddDays(-(weeksCount - 1) * 7);

        var groupedByDay = entries
            .GroupBy(entry => entry.Timestamp.StartOfDay())
            .ToDictionary(group => group.Key, group => new AggregateMetrics(group.ToList()));

        var maxTokens = 0;
        var activeDays = 0;
        foreach (var (day, metrics) in groupedByDay)
        {
            if (metrics.TotalTokens > maxTokens) maxTokens = metrics.TotalTokens;
            if (metrics.TotalTokens > 0 && day >= firstMonday && day <= today) activeDays += 1;
        }

        var columns = new List<List<HeatmapDayCell>>();
        var monthLabels = new List<HeatmapData.MonthLabel>();
        var lastMonth = -1;
        var lastLabelCol = -10;

        for (var week = 0; week < weeksCount; week++)
        {
            var weekStart = firstMonday.AddDays(week * 7);
            var month = weekStart.Month;
            if (month != lastMonth)
            {
                // Skip cramped month label right next to a previous one
                if (week - lastLabelCol >= 3)
                {
                    monthLabels.Add(new HeatmapData.MonthLabel(week, $"{month}月"));
                    lastLabelCol = week;
                }
                lastMonth = month;
            }

            var column = new List<HeatmapDayCell>();
            for (var day = 0; day < 7; day++)
            {
                var date = weekStart.AddDays(day);
                var isFuture = date > today;
                var metrics = groupedByDay.GetValueOrDefault(date) ?? new AggregateMetrics([]);
                int level;
                if (isFuture || metrics.TotalTokens == 0)
                {
                    level = 0;
                }
                else if (maxTokens <= 0)
                {
                    level = 1;
                }
                else
                {
                    var ratio = (double)metrics.TotalTokens / maxTokens;
                    level = ratio < 0.20 ? 1 : ratio < 0.45 ? 2 : ratio < 0.75 ? 3 : 4;
                }
                column.Add(new HeatmapDayCell(date, date.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
                    isFuture, level, metrics));
            }
            columns.Add(column);
        }

        return new HeatmapData(columns, monthLabels, activeDays, weeksCount);
    }

    public static string FormatCompactTokens(int n)
    {
        if (n >= 1_000_000)
        {
            return Text.Format(CultureInfo.InvariantCulture, "{0:0.00}M", n / 1_000_000.0);
        }
        if (n >= 1_000)
        {
            return Text.Format(CultureInfo.InvariantCulture, "{0:0.0}K", n / 1_000.0);
        }
        return n.ToString(CultureInfo.InvariantCulture);
    }

    // MARK: - Helper Analytics Structs

    internal sealed class AggregateMetrics
    {
        public int TotalTokens { get; private set; }
        public int InputTokens { get; private set; }
        public int OutputTokens { get; private set; }
        public int ThinkingTokens { get; private set; }
        public int CacheReadTokens { get; private set; }
        public int UncachedInputTokens { get; private set; }
        public int CallCount { get; private set; }
        public int UnreportedCallCount { get; private set; }
        public int FreeCallCount { get; private set; }
        public double AvgDurationSeconds { get; private set; }
        public double EstimatedCostUSD { get; private set; }
        public double SavedByCacheUSD { get; private set; }

        public double CacheHitRate
            => InputTokens > 0
                ? Math.Min(1.0, Math.Max(0.0, (double)CacheReadTokens / InputTokens))
                : 0;

        public AggregateMetrics(IReadOnlyList<UsageLedgerEntry> entries)
        {
            CallCount = entries.Count;
            var durationSum = 0.0;
            foreach (var entry in entries)
            {
                if (entry.UsageReported == false) UnreportedCallCount += 1;
                TotalTokens += entry.Usage.EffectiveTotalTokens;
                InputTokens += entry.Usage.InputTokens;
                OutputTokens += entry.Usage.OutputTokens;
                ThinkingTokens += entry.Usage.ThinkingTokens;
                CacheReadTokens += entry.Usage.CacheReadTokens;
                UncachedInputTokens += entry.Usage.UncachedInputTokens;
                durationSum += entry.DurationSeconds;
                if (entry.IsFreePool) FreeCallCount += 1;
                var cost = ModelPricingEstimator.EstimateCostUSD(entry);
                EstimatedCostUSD += cost.ActualUSD;
                SavedByCacheUSD += cost.SavedByCacheUSD;
            }
            AvgDurationSeconds = entries.Count == 0 ? 0 : durationSum / entries.Count;
        }
    }

    internal sealed class ModelBucket
    {
        public string Id { get; }
        public AgentConfig? Agent { get; }
        public string AgentName { get; }
        public string ModelId { get; }
        public string ModelDisplayName { get; }
        public DriverType Driver { get; }
        public bool IsFreePool { get; }
        public AggregateMetrics Metrics { get; }

        public ModelBucket(string id, AgentConfig? agent, string agentName, string modelId,
            string modelDisplayName, DriverType driver, bool isFreePool, AggregateMetrics metrics)
        {
            Id = id;
            Agent = agent;
            AgentName = agentName;
            ModelId = modelId;
            ModelDisplayName = modelDisplayName;
            Driver = driver;
            IsFreePool = isFreePool;
            Metrics = metrics;
        }

        public string ShortModelTag
        {
            get
            {
                var baseName = ModelDisplayName.Replace(" (opencode)", string.Empty);
                return Text.Count(baseName) > 14 ? Text.Prefix(baseName, 13) + "…" : baseName;
            }
        }

        public string ChartLabel
        {
            get
            {
                var shortName = Text.Count(ModelDisplayName) > 16 ? Text.Prefix(ModelDisplayName, 15) + "…" : ModelDisplayName;
                return AgentName == shortName ? AgentName : $"{AgentName} · {shortName}";
            }
        }
    }

    internal sealed class RoomBucket
    {
        public Guid Id { get; }
        public string Title { get; }
        public bool RoomExists { get; }
        public DateTimeOffset LastActiveAt { get; }
        public AggregateMetrics Metrics { get; }

        public RoomBucket(Guid id, string title, bool roomExists, DateTimeOffset lastActiveAt, AggregateMetrics metrics)
        {
            Id = id;
            Title = title;
            RoomExists = roomExists;
            LastActiveAt = lastActiveAt;
            Metrics = metrics;
        }
    }

    internal sealed record TimelineSeriesPoint(DateTimeOffset Date, string Label, string Category, int Tokens);

    /// The Swift `ModelBarPoint` helper record (unused by the macOS body, kept for parity).
    internal sealed record ModelBarPoint(string Name, string Category, int Tokens);

    internal sealed class HeatmapDayCell
    {
        public DateTimeOffset Date { get; }
        public DateTimeOffset Id => Date;
        public string DateString { get; }
        public bool IsFuture { get; }
        public int Level { get; }
        public AggregateMetrics Metrics { get; }

        public HeatmapDayCell(DateTimeOffset date, string dateString, bool isFuture, int level, AggregateMetrics metrics)
        {
            Date = date;
            DateString = dateString;
            IsFuture = isFuture;
            Level = level;
            Metrics = metrics;
        }

        /// Swift `static func ==`: compares only the date and the level.
        public bool Equals(HeatmapDayCell? other) => other is not null && Date == other.Date && Level == other.Level;

        public override bool Equals(object? obj) => Equals(obj as HeatmapDayCell);

        public override int GetHashCode() => HashCode.Combine(Date, Level);
    }

    internal sealed class HeatmapData
    {
        public sealed record MonthLabel(int Column, string Title);

        public List<List<HeatmapDayCell>> Columns { get; }
        public List<MonthLabel> MonthLabels { get; }
        public int ActiveDays { get; }
        public int TotalWeeks { get; }

        public HeatmapData(List<List<HeatmapDayCell>> columns, List<MonthLabel> monthLabels, int activeDays,
            int totalWeeks)
        {
            Columns = columns;
            MonthLabels = monthLabels;
            ActiveDays = activeDays;
            TotalWeeks = totalWeeks;
        }
    }
}
