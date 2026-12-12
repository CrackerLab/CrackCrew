using System.ComponentModel;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// MessageBubbleView.swift — one chat message: the Apple Messages blue user bubble, the quiet system
/// notice, the watchdog checkup card, or the agent surface with its header row, live streaming
/// telemetry, collapsible thinking chain, activity micro-pill, Finder-like file cards and the relay
/// line. Re-driven by <see cref="Update"/> (the store view replaces the message instead of
/// recreating the control), so the `@State` toggles survive a streaming refresh.
/// </summary>
public sealed class MessageBubbleView : UserControl
{
    private static readonly string[] PlaceholderActivities =
        ["正在思考...", "正在思考…", "思考中...", "已接单，开始处理..."];

    private ChatMessage _message;
    private AgentConfig? _agent;
    private bool _isOrchestrator;
    private double _canvasWidth = 900;
    private LiveChatMessage? _liveState;
    private readonly Action<FileCardItem>? _onOpenFile;

    private bool _showActivities;
    private bool? _userToggledThinking;
    private bool _isHovered;

    private readonly List<(FrameworkElement Element, double Hovered, double Idle)> _hoverOpacities = [];
    private DispatcherTimer? _telemetryTimer;
    private TextBlock? _telemetryText;

    public MessageBubbleView(ChatMessage message, AgentConfig? agent, bool isOrchestrator,
        double canvasWidth = 900, Action<FileCardItem>? onOpenFile = null, Action? onVisibleOutput = null,
        LiveChatMessage? liveState = null)
    {
        _message = message;
        _agent = agent;
        _isOrchestrator = isOrchestrator;
        _canvasWidth = canvasWidth;
        _liveState = liveState;
        _onOpenFile = onOpenFile;

        MouseEnter += (_, _) => SetHovered(true);
        MouseLeave += (_, _) => SetHovered(false);
        Unloaded += (_, _) => StopTelemetryTimer();

        Rebuild();
    }

    /// A store view replaces its message instead of recreating the control.
    public void Update(ChatMessage message, AgentConfig? agent, bool isOrchestrator, double canvasWidth,
        LiveChatMessage? liveState)
    {
        _message = message;
        _agent = agent;
        _isOrchestrator = isOrchestrator;
        _canvasWidth = canvasWidth;
        _liveState = liveState;
        Rebuild();
    }

    private void SetHovered(bool hovered)
    {
        if (_isHovered == hovered) return;
        _isHovered = hovered;
        ApplyHoverOpacities();
    }

    private void ApplyHoverOpacities()
    {
        foreach (var (element, hovered, idle) in _hoverOpacities)
        {
            AnimateOpacity(element, _isHovered ? hovered : idle);
        }
    }

    private static void AnimateOpacity(FrameworkElement element, double target)
    {
        element.BeginAnimation(OpacityProperty, null);
        element.BeginAnimation(OpacityProperty, new DoubleAnimation(target, TimeSpan.FromSeconds(0.16))
        {
            EasingFunction = new QuadraticEase { EasingMode = EasingMode.EaseOut }
        });
    }

    private double AiBubbleMaxWidth => Math.Min(820, Math.Max(360, (_canvasWidth - 88) * 0.76));

    private double UserBubbleMaxWidth => Math.Min(620, Math.Max(280, (_canvasWidth - 88) * 0.62));

    private Color AccentColor
    {
        get
        {
            if (_message.IsError) return ViewKit.Color("AppleRedBrush");
            if (_message.SenderType == MessageSenderType.Watchdog) return ViewKit.Color("AppleOrangeBrush");
            return _agent is { } agent ? Icons.AccentColor(agent.Accent) : ViewKit.Color("AppleBlueBrush");
        }
    }

    private string AgentHeaderTooltip
    {
        get
        {
            var name = _agent?.Name ?? _message.SenderName;
            var driverLabel = _agent is { } agent ? agent.Driver.DisplayName() : "";
            var parts = new List<string> { name };
            if (_message.ResolvedModel is { } actual && actual.Length > 0)
            {
                parts.Add($"实际模型：{actual}");
            }
            if (_message.ResolvedReasoningEffort is { } effort && effort.Length > 0)
            {
                parts.Add($"思考深度：{effort}");
            }
            if (_message.Usage is { } usage && usage.HasData)
            {
                var pct = (int)Math.Round(usage.CacheHitRate * 100);
                parts.Add($"Token：{CompactTokens.Format(usage.EffectiveTotalTokens)}（缓存命中 {pct}%）");
            }
            if (driverLabel.Length > 0)
            {
                parts.Add(driverLabel);
            }
            return string.Join(" · ", parts);
        }
    }

    private string? HoverModelBadgeText
    {
        get
        {
            if (_message.ResolvedModel is not { } actualModel || actualModel.Length == 0) return null;
            var driver = _agent?.Driver;
            var baseLabel = ModelCatalogService.Shared.FriendlyLabel(actualModel, driver);
            if (_message.ResolvedReasoningEffort is { } effort && effort.Length > 0)
            {
                var badge = ModelCatalogService.EffortShortBadge(effort);
                if (!baseLabel.Contains($"({effort})", StringComparison.OrdinalIgnoreCase))
                {
                    return $"{baseLabel} · {badge}";
                }
            }
            return baseLabel;
        }
    }

    private List<ToolActivity> VisibleActivities
    {
        get
        {
            if (_message.IsStreaming) return [.. _message.Activities];
            return _message.Activities
                .Where(activity => !PlaceholderActivities.Contains(activity.Label.Trim()))
                .ToList();
        }
    }

    private void Rebuild()
    {
        StopTelemetryTimer();
        _hoverOpacities.Clear();
        Content = _message.SenderType switch
        {
            MessageSenderType.User => UserRow(),
            MessageSenderType.System => SystemRow(),
            MessageSenderType.Watchdog => WatchdogRow(),
            _ => AgentRow()
        };
        ApplyHoverOpacities();
    }

    // MARK: - User Bubble (Authentic Apple Messages Blue in Both Light & Dark)

    private FrameworkElement UserRow()
    {
        var body = ViewKit.Body(_message.Content, 13.5, FontWeights.Normal, "UserBubbleBlueBrush");
        body.Foreground = Brushes.White;
        body.LineHeight = 13.5 * 1.33 + 3;
        body.LineStackingStrategy = LineStackingStrategy.BlockLineHeight;

        var bubble = new Border
        {
            Background = ViewKit.Brush("UserBubbleBlueBrush"),
            CornerRadius = new CornerRadius(18),
            Padding = new Thickness(15, 10, 15, 10),
            MaxWidth = UserBubbleMaxWidth,
            HorizontalAlignment = HorizontalAlignment.Right,
            Child = body
        };

        var time = ViewKit.Caption(FormatTime(_message.Timestamp), 10, FontWeights.Normal, "TextTertiaryBrush",
            monospacedDigits: true);
        time.Margin = new Thickness(0, 0, 6, 0);
        time.HorizontalAlignment = HorizontalAlignment.Right;
        _hoverOpacities.Add((time, 1.0, 0.0));

        var column = ViewKit.Column(4);
        column.Children.Add(bubble);
        column.Children.Add(time);

        // HStack { Spacer(minLength: 48) … } — the reserved 48pt gap on the leading side.
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star), MinWidth = 48 });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(column, 1);
        grid.Children.Add(column);
        return grid;
    }

    // MARK: - Quiet System Notice

    private FrameworkElement SystemRow()
    {
        FrameworkElement content;
        if (_message.FileCards.Count == 0)
        {
            content = new Border
            {
                Background = ViewKit.Brush("SubtlePillFillBrush"),
                BorderBrush = ViewKit.Brush("HairlineSubtleBrush"),
                BorderThickness = new Thickness(0.5),
                CornerRadius = new CornerRadius(999),
                Padding = new Thickness(13, 5, 13, 5),
                Child = ViewKit.Body(_message.Content, 11.5, FontWeights.Normal, "TextSecondaryBrush", TextAlignment.Center)
            };
            content.HorizontalAlignment = HorizontalAlignment.Center;
        }
        else
        {
            var column = ViewKit.Column(8);
            var header = ViewKit.Row(6);
            header.Children.Add(ViewKit.Icon("paperclip", 11, "TextSecondaryBrush"));
            header.Children.Add(new TextBlock
            {
                Text = _message.Content,
                FontSize = 12,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                VerticalAlignment = VerticalAlignment.Center
            });
            column.Children.Add(header);
            column.Children.Add(FileCardsStrip());
            content = ChatSurfaceBorder(new CornerRadius(14), isError: false, column,
                new Thickness(14, 11, 14, 11), maxWidth: 620, stretch: false);
        }

        // `.frame(maxWidth: .infinity)` — the notice spans the whole timeline width.
        return new Grid
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Children = { content }
        };
    }

    // MARK: - Watchdog Checkup Card

    private FrameworkElement WatchdogRow()
    {
        var emblem = new Grid { Width = 26, Height = 26 };
        emblem.Children.Add(new System.Windows.Shapes.Ellipse
        {
            Fill = ViewKit.Brush("SubtlePillFillBrush"),
            Stroke = ViewKit.Brush("HairlineBrush"),
            StrokeThickness = 0.5
        });
        emblem.Children.Add(new System.Windows.Shapes.Ellipse
        {
            Width = 7,
            Height = 7,
            Fill = ViewKit.Brush("AppleOrangeBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        });
        var emblemHolder = new Border { Child = emblem, VerticalAlignment = VerticalAlignment.Top, Padding = new Thickness(0, 2, 0, 0) };

        var header = ViewKit.Row(6);
        header.Children.Add(ViewKit.Caption(_message.SenderName, 12.5, FontWeights.SemiBold, "TextPrimaryBrush"));
        header.Children.Add(ViewKit.Caption("巡检", 10.5, FontWeights.Medium, "AppleOrangeBrush"));
        header.Children.Add(ViewKit.Spacer());
        header.Children.Add(ViewKit.Caption(FormatTime(_message.Timestamp), 10, FontWeights.Normal, "TextTertiaryBrush",
            monospacedDigits: true));

        var column = ViewKit.Column(6);
        column.Children.Add(header);
        var body = ViewKit.Body(_message.Content, 13, FontWeights.Normal, "TextPrimaryBrush");
        body.LineHeight = 13 * 1.33 + 3.5;
        body.LineStackingStrategy = LineStackingStrategy.BlockLineHeight;
        column.Children.Add(body);

        var bubble = ChatSurfaceBorder(new CornerRadius(16), isError: false, column,
            new Thickness(15, 11, 15, 11), maxWidth: AiBubbleMaxWidth, stretch: false);

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(40) });
        Grid.SetColumn(emblemHolder, 0);
        grid.Children.Add(emblemHolder);
        Grid.SetColumn(bubble, 1);
        bubble.HorizontalAlignment = HorizontalAlignment.Left;
        bubble.VerticalAlignment = VerticalAlignment.Top;
        grid.Children.Add(bubble);
        return grid;
    }

    // MARK: - AI Colleague Bubble (Crisp Adaptive Apple Messages Surface)

    private FrameworkElement AgentRow()
    {
        var avatar = new ModelBrandAvatarView(_agent, _message.SenderName, 28)
        {
            IsBusy = _message.IsStreaming
        };
        var avatarHolder = new Border
        {
            Child = avatar,
            VerticalAlignment = VerticalAlignment.Top,
            Padding = new Thickness(0, 2, 0, 0)
        };

        var column = ViewKit.Column(8);
        column.Children.Add(HeaderRow());
        if (VisibleActivities.Count > 0) column.Children.Add(ActivityMicroPill());
        if (_message.ThinkingContent?.Trim() is { } thinking && thinking.Length > 0)
        {
            column.Children.Add(ThinkingChainPanel(thinking));
        }
        if (_message.Content.Length > 0)
        {
            column.Children.Add(MessageBody());
        }
        else if (_message.IsStreaming && string.IsNullOrEmpty(_message.ThinkingContent))
        {
            column.Children.Add(ViewKit.Caption(VisibleActivities.Count == 0 ? "正在思考…" : "正在执行工具并整理结果…",
                13, FontWeights.Normal, "TextTertiaryBrush"));
        }
        if (_message.FileCards.Count > 0) column.Children.Add(FileCardsStrip());
        if (_message.RelayTarget is { } target)
        {
            var relay = ViewKit.Row(5);
            relay.Children.Add(ViewKit.Icon("arrow.turn.down.right", 10, "TextSecondaryBrush"));
            relay.Children.Add(ViewKit.Caption($"已转交 @{target} 继续处理", 11.5, FontWeights.Normal, "TextSecondaryBrush"));
            relay.Margin = new Thickness(0, 2, 0, 0);
            column.Children.Add(relay);
        }

        var bubble = ChatSurfaceBorder(new CornerRadius(18), isError: _message.IsError, column,
            new Thickness(16, 13, 16, 13), maxWidth: AiBubbleMaxWidth, stretch: false);

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(44) });
        Grid.SetColumn(avatarHolder, 0);
        grid.Children.Add(avatarHolder);
        Grid.SetColumn(bubble, 1);
        bubble.HorizontalAlignment = HorizontalAlignment.Left;
        bubble.VerticalAlignment = VerticalAlignment.Top;
        grid.Children.Add(bubble);
        return grid;
    }

    private FrameworkElement HeaderRow()
    {
        var row = ViewKit.Row(7);
        row.Children.Add(ViewKit.Caption(_message.SenderName, 13, FontWeights.SemiBold, "TextPrimaryBrush"));

        if (_message.IsError)
        {
            var chip = ViewKit.Caption("执行出错", 10.5, FontWeights.Medium, "ErrorTextBrush");
            var dark = ViewKit.IsDark;
            var red = ViewKit.Color("AppleRedBrush");
            row.Children.Add(new Border
            {
                Background = new SolidColorBrush(Color.FromArgb(
                    (byte)Math.Round(red.A * (dark ? 0.16 : 0.11)), red.R, red.G, red.B)),
                CornerRadius = new CornerRadius(999),
                Padding = new Thickness(7, 2, 7, 2),
                VerticalAlignment = VerticalAlignment.Center,
                Child = chip
            });
        }
        else if (_isOrchestrator)
        {
            row.Children.Add(ViewKit.Caption("总控", 10.5, FontWeights.Medium, "TextTertiaryBrush"));
        }

        if (_message.IsStreaming)
        {
            row.Children.Add(new MiniSpinner(10) { VerticalAlignment = VerticalAlignment.Center });
            row.Children.Add(LiveTelemetryLabel());
        }
        else if (_message.DurationSeconds is { } duration)
        {
            var label = ViewKit.Caption(string.Format(CultureInfo.InvariantCulture, "{0:0.0}s", duration),
                10.5, FontWeights.Normal, "TextTertiaryBrush", monospacedDigits: true);
            _hoverOpacities.Add((label, 1.0, 0.72));
            row.Children.Add(label);
        }

        if (HoverModelBadgeText is { } badgeText)
        {
            var badge = ViewKit.Caption(badgeText, 10, FontWeights.Normal, "TextTertiaryBrush", maxWidth: 320);
            badge.FontFamily = new FontFamily("Cascadia Mono, Consolas");
            var pill = new Border
            {
                Background = ViewKit.Brush("SubtlePillFillBrush"),
                CornerRadius = new CornerRadius(999),
                Padding = new Thickness(6, 1.5, 6, 1.5),
                VerticalAlignment = VerticalAlignment.Center,
                Child = badge
            };
            // Visible while hovered or streaming (`opacity(isHovered || message.isStreaming ? 0.95 : 0.0)`).
            _hoverOpacities.Add((pill, 0.95, _message.IsStreaming ? 0.95 : 0.0));
            row.Children.Add(pill);
        }

        row.Children.Add(ViewKit.Spacer());

        var time = ViewKit.Caption(FormatTime(_message.Timestamp), 10, FontWeights.Normal, "TextTertiaryBrush",
            monospacedDigits: true);
        _hoverOpacities.Add((time, 1.0, 0.55));
        row.Children.Add(time);

        row.ToolTip = AgentHeaderTooltip;
        return row;
    }

    // MARK: - Unified Live Streaming Telemetry (Elapsed Timer + Stage + Token/s Rate)

    private FrameworkElement LiveTelemetryLabel()
    {
        _telemetryText = new TextBlock
        {
            FontSize = 10.5,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        Typography.SetNumeralAlignment(_telemetryText, FontNumeralAlignment.Tabular);
        // Swift `TimelineView(.periodic(from: .now, by: 1.0))` — the timer exists only while mounted.
        _telemetryTimer = new DispatcherTimer(DispatcherPriority.Background) { Interval = TimeSpan.FromSeconds(1) };
        _telemetryTimer.Tick += (_, _) => RefreshTelemetry();
        _telemetryTimer.Start();
        RefreshTelemetry();
        return _telemetryText;
    }

    private void RefreshTelemetry()
    {
        if (_telemetryText is null) return;
        var now = DateTimeOffset.Now;
        var startedAt = _liveState?.StartedAt ?? _message.Timestamp;
        var elapsed = Math.Max(0, (int)(now - startedAt).TotalSeconds);
        var lastEvent = _liveState?.LastEventAt ?? startedAt;
        var idle = Math.Max(0, (int)(now - lastEvent).TotalSeconds);
        var hasThinking = !string.IsNullOrEmpty(_message.ThinkingContent);

        string phase;
        if (_message.Content.Length > 0) phase = "输出中";
        else if (hasThinking) phase = "思考中";
        else if (VisibleActivities.Count > 0) phase = "工具处理中";
        else if (idle >= 20) phase = "深度思考（等待响应）";
        else phase = "思考中";

        var ratePart = "";
        if (_liveState?.EstimatedTokensPerSecond(now) is { } rate && rate >= 1)
        {
            ratePart = $" · ~{(int)Math.Round(rate)} tok/s";
        }

        var thinkTokPart = "";
        if (_liveState is { } live && live.LiveThinkingTokens > 0)
        {
            thinkTokPart = $" · 思考 {CompactTokens.Format(live.LiveThinkingTokens)}";
        }

        _telemetryText.Text = $"{phase} {elapsed}s{ratePart}{thinkTokPart}";
        _telemetryText.Foreground = idle >= 20 && _message.Content.Length == 0 && !hasThinking
            ? ViewKit.Brush("AppleOrangeBrush")
            : ViewKit.Brush("TextSecondaryBrush");
    }

    private void StopTelemetryTimer()
    {
        _telemetryTimer?.Stop();
        _telemetryTimer = null;
        _telemetryText = null;
    }

    // MARK: - Collapsible Thinking Chain Panel

    private FrameworkElement ThinkingChainPanel(string thinking)
    {
        var isActivelyThinking = _message.IsStreaming && _message.Content.Length == 0;
        var isExpanded = _userToggledThinking ?? isActivelyThinking;

        var toggle = ViewKit.Row(5);
        toggle.Children.Add(ViewKit.Icon(isExpanded ? "chevron.down" : "chevron.right", 8.5, "TextTertiaryBrush"));
        toggle.Children.Add(ViewKit.Icon("brain", 10, isActivelyThinking ? "AppleBlueBrush" : "TextTertiaryBrush"));
        toggle.Children.Add(ViewKit.Caption(
            isActivelyThinking ? $"正在思考（{Text.Count(thinking)} 字）" : $"思考过程（{Text.Count(thinking)} 字）",
            11, FontWeights.Medium, "TextSecondaryBrush"));
        var toggleButton = PlainButton.Make(PillSurface(toggle, new Thickness(9, 4, 9, 4)), 999,
            toolTip: null);
        toggleButton.HorizontalAlignment = HorizontalAlignment.Left;
        toggleButton.Click += (_, _) =>
        {
            _userToggledThinking = !isExpanded;
            Rebuild();
        };

        var column = ViewKit.Column(6);
        column.Children.Add(toggleButton);
        if (isExpanded)
        {
            var text = ViewKit.Body(thinking, 11.5, FontWeights.Normal, "TextSecondaryBrush");
            text.LineHeight = 11.5 * 1.33 + 3;
            text.LineStackingStrategy = LineStackingStrategy.BlockLineHeight;
            var scroll = new ScrollViewer
            {
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                MaxHeight = 148,
                Content = text
            };
            var pill = ViewKit.Color("SubtlePillFillBrush");
            var detail = new Border
            {
                Background = new SolidColorBrush(Color.FromArgb((byte)Math.Round(pill.A * 0.65), pill.R, pill.G, pill.B)),
                BorderBrush = ViewKit.Brush("HairlineSubtleBrush"),
                BorderThickness = new Thickness(0.5),
                CornerRadius = new CornerRadius(10),
                Padding = new Thickness(11, 8, 11, 8),
                Child = scroll
            };
            ViewKit.Fade(detail, visible: true, seconds: 0.22);
            column.Children.Add(detail);
        }
        return column;
    }

    // MARK: - Whisper-Quiet Activity Micro-Pill

    private FrameworkElement ActivityMicroPill()
    {
        var items = VisibleActivities;
        string summaryLabel;
        if (_message.IsStreaming)
        {
            summaryLabel = items.Count > 0 ? items[^1].Label : "处理中…";
        }
        else if (items.Count == 1)
        {
            summaryLabel = items[0].Label;
        }
        else
        {
            summaryLabel = $"已执行 {items.Count} 项操作";
        }

        var toggle = ViewKit.Row(5);
        toggle.Children.Add(ViewKit.Icon(_showActivities ? "chevron.down" : "chevron.right", 8.5, "TextTertiaryBrush"));
        toggle.Children.Add(ViewKit.Caption(summaryLabel, 11, FontWeights.Normal, "TextSecondaryBrush"));
        var toggleButton = PlainButton.Make(PillSurface(toggle, new Thickness(9, 4, 9, 4)), 999);
        toggleButton.HorizontalAlignment = HorizontalAlignment.Left;
        toggleButton.Click += (_, _) =>
        {
            _showActivities = !_showActivities;
            Rebuild();
        };

        var column = ViewKit.Column(5);
        column.Children.Add(toggleButton);
        if (_showActivities)
        {
            var list = ViewKit.Column(4);
            foreach (var activity in items)
            {
                var row = ViewKit.Row(7);
                row.Children.Add(new System.Windows.Shapes.Ellipse
                {
                    Width = 3.5,
                    Height = 3.5,
                    Fill = ViewKit.Brush("TextTertiaryBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                });
                row.Children.Add(ViewKit.Caption(activity.Label, 11, FontWeights.Normal, "TextSecondaryBrush"));
                list.Children.Add(row);
            }
            list.Margin = new Thickness(10, 2, 0, 2);
            ViewKit.Fade(list, visible: true, seconds: 0.22);
            column.Children.Add(list);
        }
        return column;
    }

    // MARK: - Finder-Like Liquid Glass File Cards

    private FrameworkElement FileCardsStrip()
    {
        var column = ViewKit.Column(6);
        column.Margin = new Thickness(0, 2, 0, 0);
        foreach (var card in _message.FileCards)
        {
            column.Children.Add(FileCardRow(card, IconForFile(card.FileName), FormatBytes(card.SizeBytes)));
        }
        return column;
    }

    private FrameworkElement FileCardRow(FileCardItem card, string iconName, string sizeLabel)
    {
        var iconBox = new Border
        {
            Width = 30,
            Height = 30,
            CornerRadius = new CornerRadius(8),
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            BorderBrush = ViewKit.Brush("HairlineSubtleBrush"),
            BorderThickness = new Thickness(0.5),
            Child = ViewKit.Icon(iconName, 13.5, "TextPrimaryBrush")
        };

        var name = ViewKit.Caption(card.FileName, 12.5, FontWeights.Medium, "TextPrimaryBrush", maxWidth: 380);
        var size = ViewKit.Caption(sizeLabel, 10.5, FontWeights.Normal, "TextTertiaryBrush", monospacedDigits: true);
        var labels = ViewKit.Column(1);
        labels.Children.Add(name);
        labels.Children.Add(size);

        var trailing = ViewKit.Icon("arrow.up.forward", 11, "TextTertiaryBrush");
        trailing.Margin = new Thickness(0, 0, 4, 0);
        trailing.VerticalAlignment = VerticalAlignment.Center;

        var row = ViewKit.Row(10);
        row.Children.Add(iconBox);
        row.Children.Add(labels);
        row.Children.Add(ViewKit.Spacer());
        row.Children.Add(trailing);

        var card12 = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCard"),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(10, 8, 10, 8),
            Child = row,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };

        var button = PlainButton.Make(card12, 12, () => _onOpenFile?.Invoke(card),
            automationName: card.FileName, toolTip: $"点击打开 {card.FileName}", stretch: true);
        button.MouseEnter += (_, _) => trailing.Foreground = ViewKit.Brush("TextPrimaryBrush");
        button.MouseLeave += (_, _) => trailing.Foreground = ViewKit.Brush("TextTertiaryBrush");
        return button;
    }

    // MARK: - Body & Surfaces

    private FrameworkElement MessageBody()
    {
        // `messageMarkdown` at 13.5pt with the error red when the run failed. Swift renders bodies
        // over 4 096 bytes through LongMessageMarkdown with incremental background formatting; WPF
        // renders them with the same inline parser synchronously.
        var brush = _message.IsError ? ViewKit.Brush("ErrorTextBrush") : ViewKit.Brush("TextPrimaryBrush");
        return MarkdownText.Build(_message.Content, 13.5, FontWeights.Normal, brush, lineSpacing: 4);
    }

    private static FrameworkElement PillSurface(FrameworkElement content, Thickness padding)
        => new Border
        {
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            BorderBrush = ViewKit.Brush("HairlineSubtleBrush"),
            BorderThickness = new Thickness(0.5),
            CornerRadius = new CornerRadius(999),
            Padding = padding,
            Child = content
        };

    /// `adaptiveChatSurface(cornerRadius:isError:)` — the theme `ChatSurface` style at radius 18; the
    /// other radii (14/16) rebuild the same brushes here. The surface hugs its content like the
    /// SwiftUI `frame(maxWidth:alignment:)` stack.
    private static Border ChatSurfaceBorder(CornerRadius cornerRadius, bool isError, FrameworkElement content,
        Thickness padding, double maxWidth, bool stretch)
        => new HugWidthBorder
        {
            Background = ViewKit.Brush("IncomingBubbleFillBrush"),
            BorderBrush = isError ? ViewKit.Brush("ErrorTextBrush") : ViewKit.Brush("HairlineSubtleBrush"),
            BorderThickness = new Thickness(0.55),
            CornerRadius = cornerRadius,
            Padding = padding,
            MaxWidth = maxWidth,
            HorizontalAlignment = stretch ? HorizontalAlignment.Stretch : HorizontalAlignment.Left,
            Child = content
        };

    // MARK: - Formatting Helpers

    private static string FormatTime(DateTimeOffset date) => date.ToString("HH:mm", CultureInfo.InvariantCulture);

    private static string FormatBytes(long bytes)
    {
        if (bytes < 1024) return $"{bytes} B";
        if (bytes < 1024 * 1024) return string.Format(CultureInfo.InvariantCulture, "{0:0.0} KB", bytes / 1024.0);
        return string.Format(CultureInfo.InvariantCulture, "{0:0.0} MB", bytes / (1024.0 * 1024.0));
    }

    private static string IconForFile(string name)
    {
        var ext = System.IO.Path.GetExtension(name).ToLowerInvariant().TrimStart('.');
        return ext switch
        {
            "md" or "txt" or "rtf" => "doc.text",
            "pdf" => "doc.richtext",
            "png" or "jpg" or "jpeg" or "webp" or "svg" => "photo",
            "csv" or "xlsx" or "xls" => "tablecells",
            "swift" or "py" or "ts" or "js" or "json" or "html" or "css" => "chevron.left.forwardslash.chevron.right",
            _ => "doc"
        };
    }
}

/// <summary>
/// `LiveMessageBubble` — a streaming message: one persistent <see cref="MessageBubbleView"/> re-driven
/// by the live message's updates (the `.onReceive(live.$message.dropFirst())` of the Swift view calls
/// back into the timeline so it can keep following the bottom).
/// </summary>
public sealed class LiveMessageBubble : UserControl
{
    private readonly LiveChatMessage _live;
    private readonly MessageBubbleView _bubble;
    private readonly AgentConfig? _agent;
    private readonly bool _isOrchestrator;
    private double _canvasWidth;
    private readonly Action _onVisibleOutput;

    public LiveMessageBubble(LiveChatMessage live, AgentConfig? agent, bool isOrchestrator, double canvasWidth,
        Action<FileCardItem> onOpenFile, Action onVisibleOutput)
    {
        _live = live;
        _agent = agent;
        _isOrchestrator = isOrchestrator;
        _canvasWidth = canvasWidth;
        _onVisibleOutput = onVisibleOutput;
        _bubble = new MessageBubbleView(live.Message, agent, isOrchestrator, canvasWidth, onOpenFile,
            onVisibleOutput, live);
        Content = _bubble;
        _live.PropertyChanged += OnLiveChanged;
        Unloaded += (_, _) => _live.PropertyChanged -= OnLiveChanged;
        Loaded += (_, _) =>
        {
            _live.PropertyChanged -= OnLiveChanged;
            _live.PropertyChanged += OnLiveChanged;
        };
    }

    /// The live message this bubble is bound to (identity check for the timeline's bubble reuse).
    public LiveChatMessage Live => _live;

    /// The timeline's canvas width changed; re-drive the persistent inner bubble.
    public void ReDrive(double canvasWidth)
    {
        _canvasWidth = canvasWidth;
        _bubble.Update(_live.Message, _agent, _isOrchestrator, canvasWidth, _live);
    }

    private void OnLiveChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is not (nameof(LiveChatMessage.Message) or null)) return;
        _bubble.Update(_live.Message, _agent, _isOrchestrator, _canvasWidth, _live);
        _onVisibleOutput();
    }
}
