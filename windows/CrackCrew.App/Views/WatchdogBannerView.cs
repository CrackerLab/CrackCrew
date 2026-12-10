using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// WatchdogBannerView.swift — the implicit Dynamic Island for an active supervisor review and the
/// progressive-disclosure Watchdog HUD. Renders zero height, zero chrome and zero timer wakeups when
/// idle: the one-second timer (Swift `TimelineView(.periodic)`) exists only while something is shown.
/// </summary>
public sealed class WatchdogBannerView : StoreView
{
    private readonly DispatcherTimer _clock = new(DispatcherPriority.Background) { Interval = TimeSpan.FromSeconds(1) };
    private readonly SpacedPanel _stack = ViewKit.Column(8);

    public WatchdogBannerView(OrchestratorStore store) : base(store)
    {
        _clock.Tick += (_, _) => Update();
        Content = new Border
        {
            Padding = new Thickness(20, 2, 20, 6),
            Child = _stack
        };
        // The one-second tick rebuilds the whole stack; once detached, stop instead of paying one
        // last pointless rebuild on the next tick.
        Unloaded += (_, _) => _clock.Stop();
    }

    private ActiveReviewState? ActiveReview => Store.CurrentRoomActiveReview;

    private WatchdogConfig? ActiveWatchdog
        => Store.CurrentRoom?.Watchdog is { IsEnabled: true } watchdog ? watchdog : null;

    private bool HasVisibleContent => ActiveReview is not null || Store.PendingWatchdogProposal is not null
        || ActiveWatchdog is not null;

    protected override void Update()
    {
        var visible = IsLoaded && HasVisibleContent;
        if (visible && !_clock.IsEnabled) _clock.Start();
        else if (!visible && _clock.IsEnabled) _clock.Stop();

        Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        _stack.Children.Clear();
        if (!visible) return;

        var now = DateTimeOffset.Now;
        if (ActiveReview is { } review) _stack.Children.Add(ActiveReviewIsland(review, now));
        if (Store.PendingWatchdogProposal is { } proposal) _stack.Children.Add(WatchdogProposalCard(proposal));
        if (Store.CurrentRoom is { } room && ActiveWatchdog is { } watchdog)
        {
            _stack.Children.Add(ActiveWatchdogPill(room, watchdog, now));
        }
    }

    private FrameworkElement ActiveReviewIsland(ActiveReviewState review, DateTimeOffset now)
    {
        var accent = Icons.AccentColor(review.Accent);
        var row = ViewKit.Row(8);
        row.Children.Add(new AppleStatusDot
        {
            Color = accent,
            IsActive = true,
            Width = 6,
            Height = 6
        });
        row.Children.Add(ViewKit.Caption(review.Headline, 12, FontWeights.Medium, "TextPrimaryBrush"));

        if (review.StageLabel.Length > 0)
        {
            row.Children.Add(ViewKit.Caption("·", 12, FontWeights.Normal, "TextTertiaryBrush"));
            row.Children.Add(ViewKit.Caption(review.StageLabel, 11.5, FontWeights.Normal, "TextSecondaryBrush", maxWidth: 260));
        }
        row.Children.Add(ViewKit.Caption(ElapsedText(review.StartedAt, now), 11, FontWeights.Normal, "TextTertiaryBrush",
            monospacedDigits: true, marginLeft: 2));

        var layered = new Grid();
        layered.Children.Add(row);
        // The slow highlight that marks a running review.
        layered.Children.Add(new AppleShimmerOverlay());

        var capsule = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(14, 7, 14, 7),
            HorizontalAlignment = HorizontalAlignment.Left,
            Child = layered
        };
        capsule.Loaded += (_, _) => Tint(capsule, accent);
        return capsule;
    }

    private FrameworkElement WatchdogProposalCard(PendingWatchdogProposal proposal)
    {
        var orange = ViewKit.Color("AppleOrangeBrush");
        var row = new Grid();
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.ColumnDefinitions.Add(new ColumnDefinition());

        var dot = new AppleStatusDot
        {
            Color = orange,
            IsActive = true,
            Width = 7,
            Height = 7,
            Margin = new Thickness(0, 0, 12, 0),
            VerticalAlignment = VerticalAlignment.Center
        };
        row.Children.Add(dot);

        var text = ViewKit.Column(2);
        text.Children.Add(ViewKit.Caption("开启定时监工？", 12.5, FontWeights.SemiBold, "TextPrimaryBrush"));
        text.Children.Add(ViewKit.Caption(
            $"{proposal.SupervisorName} 每 {proposal.IntervalMinutes} 分钟巡检 {proposal.TargetName}（最多自动重启 {proposal.MaxRestarts} 次）",
            11.5, FontWeights.Normal, "TextSecondaryBrush"));
        Grid.SetColumn(text, 1);
        row.Children.Add(text);

        var ignore = ViewKit.TextButton("忽略", 12, FontWeights.Normal, "TextSecondaryBrush", new Thickness(10, 5, 10, 5));
        ignore.Click += (_, _) => Store.DismissWatchdogProposal();
        ignore.Margin = new Thickness(12, 0, 0, 0);
        Grid.SetColumn(ignore, 2);
        row.Children.Add(ignore);

        var start = ViewKit.TextButton("启动监工", 12, FontWeights.Medium, "UserBubbleBlueBrush", new Thickness(13, 5, 13, 5),
            fill: ViewKit.Brush("UserBubbleBlueBrush"));
        start.Foreground = Brushes.White;
        start.Click += (_, _) => Store.ConfirmWatchdogProposal(proposal);
        start.Margin = new Thickness(12, 0, 0, 0);
        Grid.SetColumn(start, 3);
        row.Children.Add(start);

        var card = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCard"),
            Padding = new Thickness(14, 10, 14, 10),
            CornerRadius = new CornerRadius(16),
            MaxWidth = 720,
            Child = row
        };
        return card;
    }

    private FrameworkElement ActiveWatchdogPill(TaskRoom room, WatchdogConfig watchdog, DateTimeOffset now)
    {
        var orange = ViewKit.Color("AppleOrangeBrush");
        var targetName = Store.Agents.FirstOrDefault(agent => agent.Id == watchdog.TargetAgentId)?.Name ?? watchdog.TargetAgentId;
        var supervisorName = Store.Agents.FirstOrDefault(agent => agent.Id == watchdog.SupervisorAgentId)?.Name ?? watchdog.SupervisorAgentId;

        var row = ViewKit.Row(8);
        row.Children.Add(new AppleStatusDot { Color = orange, IsActive = true, Width = 6, Height = 6 });
        row.Children.Add(ViewKit.Caption("监工中", 11.5, FontWeights.Medium, "TextPrimaryBrush"));
        row.Children.Add(ViewKit.Caption($"{supervisorName} → {targetName}", 11.5, FontWeights.Normal, "TextSecondaryBrush"));

        if (watchdog.NextCheckAt is { } next)
        {
            row.Children.Add(ViewKit.Caption("·", 11.5, FontWeights.Normal, "TextTertiaryBrush"));
            row.Children.Add(ViewKit.Caption($"下次 {CountdownText(next, now)}", 11, FontWeights.Normal, "TextSecondaryBrush",
                monospacedDigits: true));
        }
        if (watchdog.RestartsUsed > 0)
        {
            row.Children.Add(ViewKit.Caption($"· 重启 {watchdog.RestartsUsed}/{watchdog.MaxRestarts}", 11, FontWeights.Normal,
                "AppleOrangeBrush", monospacedDigits: true));
        }

        row.Children.Add(ViewKit.Hairline(12, new Thickness(4, 0, 4, 0)));

        var checkNow = ViewKit.TextButton("立即巡检", 11, FontWeights.Medium, "TextPrimaryBrush", new Thickness(8, 3, 8, 3),
            fill: ViewKit.Brush("SubtlePillFillBrush"));
        checkNow.Click += (_, _) => Store.RunWatchdogCheckNow(room.Id);
        row.Children.Add(checkNow);

        var stop = ViewKit.IconButton("xmark", "停止定时监工", 9.5, width: 20, height: 20, fill: ViewKit.Brush("SubtlePillFillBrush"));
        stop.Click += (_, _) => Store.StopWatchdog(room.Id);
        row.Children.Add(stop);

        return new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(12, 6, 12, 6),
            HorizontalAlignment = HorizontalAlignment.Left,
            Child = row
        };
    }

    private static string ElapsedText(DateTimeOffset start, DateTimeOffset now)
    {
        var seconds = Math.Max(0, (int)(now - start).TotalSeconds);
        return string.Create(System.Globalization.CultureInfo.InvariantCulture, $"{seconds / 60:00}:{seconds % 60:00}");
    }

    private static string CountdownText(DateTimeOffset date, DateTimeOffset now)
    {
        var difference = Math.Max(0, (int)(date - now).TotalSeconds);
        if (difference < 60) return $"{difference}秒";
        var minutes = difference / 60;
        if (minutes < 60) return $"{minutes}分钟";
        var hours = minutes / 60;
        var remainder = minutes % 60;
        return remainder == 0 ? $"{hours}小时" : $"{hours}小时{remainder}分";
    }

    /// `liquidGlassCapsule(tint:)`: the theme brushes are swapped on appearance changes, so the tinted
    /// copy is rebuilt whenever the capsule loads and the accent is known.
    private void Tint(Border capsule, Color accent)
    {
        if (capsule.Background is SolidColorBrush fill)
        {
            capsule.Background = new SolidColorBrush(Blend(fill.Color, accent, 0.22));
            capsule.BorderBrush = new SolidColorBrush(Blend(ViewKit.Color("GlassRimBrush"), accent, 0.35));
        }
    }

    private static Color Blend(Color from, Color to, double amount)
        => Color.FromRgb(
            (byte)Math.Round(from.R + (to.R - from.R) * amount),
            (byte)Math.Round(from.G + (to.G - from.G) * amount),
            (byte)Math.Round(from.B + (to.B - from.B) * amount));
}
