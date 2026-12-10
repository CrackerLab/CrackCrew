using System.Diagnostics;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Controls.Primitives;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// `Spacer()` for the shell views. Identical to <see cref="ViewKit.Spacer"/> except it opts the
/// element out of layout rounding: the windows inherit <c>UseLayoutRounding=True</c> and on
/// fractional DPI scales the rounded <c>DesiredSize</c> of a 1pt spacer exceeds the
/// <c>SpacedPanel.IsSpacer</c> threshold (<c>&lt;= 1</c>), so the stock spacer would never stretch.
/// (Infrastructure keeps its own spacer; the views here use this one.)
/// </summary>
internal static class ShellKit
{
    public static FrameworkElement Spacer() => new Border
    {
        Width = 1,
        Height = 1,
        HorizontalAlignment = HorizontalAlignment.Stretch,
        VerticalAlignment = VerticalAlignment.Stretch,
        UseLayoutRounding = false
    };
}

/// <summary>
/// RoomSidebarView.swift — the translucent list of task rooms: the split "新任务" capsule, the room
/// rows, and the usage / galaxy / settings entries pinned to the bottom.
/// </summary>
public sealed class RoomSidebarView : StoreView
{
    private readonly Binding<bool> _showGalaxyView;
    private readonly Binding<bool> _showUsageView;
    private readonly Binding<bool> _showNewTaskCrewPopover;
    private readonly Binding<HashSet<string>> _customNewTaskIds;
    private readonly Binding<bool> _showFreeNewTaskMembers;
    private readonly Action _onOpenSettings;
    private readonly SpacedPanel _stack = ViewKit.Column(10);
    private FrameworkElement? _newTaskAnchor;
    private Popup? _newTaskPopover;

    public RoomSidebarView(OrchestratorStore store, Binding<bool> showGalaxyView, Binding<bool> showUsageView,
        Binding<bool> showNewTaskCrewPopover, Binding<HashSet<string>> customNewTaskIds,
        Binding<bool> showFreeNewTaskMembers, Action onOpenSettings) : base(store)
    {
        _showGalaxyView = showGalaxyView;
        _showUsageView = showUsageView;
        _showNewTaskCrewPopover = showNewTaskCrewPopover;
        _customNewTaskIds = customNewTaskIds;
        _showFreeNewTaskMembers = showFreeNewTaskMembers;
        _onOpenSettings = onOpenSettings;

        var body = new Border
        {
            Width = 222,
            Background = ViewKit.Brush("SidebarTintBrush"),
            Child = _stack
        };
        // `.overlay(Rectangle().fill(hairline).frame(width: 0.5), alignment: .trailing)`
        var root = new Grid();
        root.Children.Add(body);
        var rim = new Border
        {
            Width = 1,
            HorizontalAlignment = HorizontalAlignment.Right,
            Background = ViewKit.Brush("HairlineBrush")
        };
        root.Children.Add(rim);
        Content = root;
    }

    protected override bool RefreshesOn(string? propertyName) => propertyName is null
        || propertyName is nameof(OrchestratorStore.Rooms) or nameof(OrchestratorStore.SelectedRoomId)
            or nameof(OrchestratorStore.Agents) or nameof(OrchestratorStore.TodayTotalTokens)
            or nameof(OrchestratorStore.GalaxySnapshot) or nameof(OrchestratorStore.RuntimeByRoom);

    protected override void Update()
    {
        _stack.Children.Clear();

        _stack.Children.Add(NewTaskCapsule());

        var list = new StackPanel { Margin = new Thickness(10, 2, 10, 2) };
        foreach (var room in Store.Rooms)
        {
            list.Children.Add(RoomRow(room));
        }
        _stack.Children.Add(new ScrollViewer { Content = list, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });

        _stack.Children.Add(ShellKit.Spacer());

        var bottom = new StackPanel();
        var separator = new Border
        {
            Height = 0.5,
            Background = ViewKit.Brush("HairlineSubtleBrush"),
            Margin = new Thickness(12, 0, 12, 8)
        };
        bottom.Children.Add(separator);
        bottom.Children.Add(UsageRow());
        bottom.Children.Add(GalaxyRow());
        bottom.Children.Add(SettingsRow());
        _stack.Children.Add(bottom);
    }

    // MARK: - Split New Task Capsule

    private FrameworkElement NewTaskCapsule()
    {
        var row = ViewKit.Row(0);

        var left = ViewKit.Row(7);
        left.Children.Add(new CrackerMiniGlyph { Width = 14, Height = 14, Margin = new Thickness(0) });
        left.Children.Add(ViewKit.Caption("新任务", 12.5, FontWeights.SemiBold, "TextPrimaryBrush"));
        left.Children.Add(ShellKit.Spacer());
        var leftButton = ClickArea(left, new Thickness(11, 0, 6, 0), new Thickness(0, 0, 0, 0));
        leftButton.Height = 34;
        ToolTipService.SetToolTip(leftButton, "使用默认班底立即新建任务群");
        leftButton.MouseLeftButtonUp += (_, _) =>
        {
            _showGalaxyView.Value = false;
            _showUsageView.Value = false;
            Store.CreateNewRoom("新任务", seedWelcome: false);
        };
        row.Children.Add(leftButton);

        row.Children.Add(ViewKit.Hairline(16, new Thickness(0)));

        var chevron = ViewKit.Icon("chevron.down", 9.5, "TextSecondaryBrush");
        chevron.FontWeight = FontWeights.SemiBold;
        var chevronHost = new Grid { Width = 28, Height = 34, Background = Brushes.Transparent };
        chevronHost.Children.Add(chevron);
        var chevronButton = ClickArea(chevronHost, new Thickness(0), new Thickness(0));
        ToolTipService.SetToolTip(chevronButton, "选择群成员组合新建任务");
        chevronButton.MouseLeftButtonUp += (_, _) => ToggleNewTaskCrewPopover();
        row.Children.Add(chevronButton);
        _newTaskAnchor = chevronButton;

        var capsule = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCard"),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(0),
            Height = 34,
            Child = row,
            Margin = new Thickness(12, 48, 12, 0)
        };
        // `.allowsWindowActivationEvents()` has no WPF equivalent; the capsule stays a plain card.
        return capsule;
    }

    private void ToggleNewTaskCrewPopover()
    {
        if (_newTaskPopover is { IsOpen: true })
        {
            _newTaskPopover.IsOpen = false;
            return;
        }
        _customNewTaskIds.Value = [];
        _showFreeNewTaskMembers.Value = false;
        var content = Popovers.Surface(
            new NewTaskCrewPopover(Store, _customNewTaskIds, _showFreeNewTaskMembers, OnCreateFromSelection),
            new Thickness(0));
        _newTaskPopover = Popovers.Show(_newTaskAnchor!, content);
        _newTaskPopover.Closed += (_, _) => { _newTaskPopover = null; _showNewTaskCrewPopover.Value = false; };
        _showNewTaskCrewPopover.Value = true;
    }

    private void OnCreateFromSelection(IReadOnlyList<string> ids)
    {
        if (_newTaskPopover is { IsOpen: true }) _newTaskPopover.IsOpen = false;
        _showNewTaskCrewPopover.Value = false;
        _showGalaxyView.Value = false;
        _showUsageView.Value = false;
        Store.CreateNewRoom("新任务", seedWelcome: false, customMemberIds: ids);
    }

    // MARK: - Room rows

    private FrameworkElement RoomRow(TaskRoom room)
    {
        var isSelected = !_showGalaxyView.Value && !_showUsageView.Value && room.Id == Store.SelectedRoomId;
        var isRunning = Store.IsRoomBusy(room.Id);
        var hasWatchdog = room.Watchdog is { IsEnabled: true };

        var row = ViewKit.Row(8);
        if (hasWatchdog)
        {
            row.Children.Add(new Border
            {
                Width = 5.5,
                Height = 5.5,
                CornerRadius = new CornerRadius(2.75),
                Background = ViewKit.Brush("AppleOrangeBrush"),
                VerticalAlignment = VerticalAlignment.Center
            });
        }

        var text = ViewKit.Column(2);
        text.Children.Add(ViewKit.Caption(room.Title, 12.5, isSelected ? FontWeights.SemiBold : FontWeights.Regular,
            isSelected ? "TextPrimaryBrush" : "TextSecondaryBrush"));
        text.Children.Add(ViewKit.Caption(ShortDate(room.UpdatedAt), 10, FontWeights.Normal, "TextTertiaryBrush",
            monospacedDigits: true));
        row.Children.Add(text);

        row.Children.Add(ShellKit.Spacer());

        if (isRunning)
        {
            var spinner = new SidebarRunningSpinner { Width = 12, Height = 12 };
            ToolTipService.SetToolTip(spinner, "该任务群正在运行中");
            row.Children.Add(spinner);
        }

        var card = new Border
        {
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(isSelected ? 12 : 10, 7.5, 10, 7.5),
            Child = row,
            Cursor = Cursors.Hand,
            Background = Brushes.Transparent
        };
        var selectedCapsule = new Border
        {
            Width = 3,
            Height = 22,
            CornerRadius = new CornerRadius(1.5),
            Background = ViewKit.Brush("AppleBlueBrush"),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(3.5, 0, 0, 0),
            Visibility = isSelected ? Visibility.Visible : Visibility.Collapsed,
            IsHitTestVisible = false
        };
        var layered = new Grid();
        layered.Children.Add(card);
        layered.Children.Add(selectedCapsule);

        ApplyRowSurface(card, isSelected, hovered: false);

        var rowRoot = new Border { Child = layered, Cursor = Cursors.Hand, Background = Brushes.Transparent };
        rowRoot.MouseEnter += (_, _) => ApplyRowSurface(card, isSelected, hovered: true);
        rowRoot.MouseLeave += (_, _) => ApplyRowSurface(card, isSelected, hovered: false);
        rowRoot.MouseLeftButtonUp += (_, _) =>
        {
            _showGalaxyView.Value = false;
            _showUsageView.Value = false;
            Store.SelectRoom(room.Id);
        };

        var menu = new ContextMenu();
        var openItem = new MenuItem { Header = "在访达中打开文件夹" };
        openItem.Click += (_, _) => OpenRoomFolder(room);
        var deleteItem = new MenuItem { Header = "删除任务群", Foreground = ViewKit.Brush("ErrorTextBrush") };
        deleteItem.Click += (_, _) => Store.DeleteRoom(room);
        menu.Items.Add(openItem);
        menu.Items.Add(new Separator());
        menu.Items.Add(deleteItem);
        rowRoot.ContextMenu = menu;

        return rowRoot;
    }

    private void ApplyRowSurface(Border card, bool isSelected, bool hovered)
    {
        var dark = ViewKit.IsDark;
        if (isSelected)
        {
            card.Background = new SolidColorBrush(WithAlpha(Colors.White, dark ? 0.12 : 0.88));
            card.BorderThickness = new Thickness(0.75);
            card.BorderBrush = new SolidColorBrush(WithAlpha(ViewKit.Color("AppleBlueBrush"), dark ? 0.30 : 0.20));
            card.Effect = dark
                ? null
                : new System.Windows.Media.Effects.DropShadowEffect
                {
                    BlurRadius = 5,
                    ShadowDepth = 1.5,
                    Opacity = 0.07,
                    Color = Color.FromRgb(10, 61, 158)
                };
        }
        else
        {
            card.BorderThickness = new Thickness(0);
            card.Effect = null;
            card.Background = hovered ? ViewKit.Brush("SidebarRowHoverFillBrush") : Brushes.Transparent;
        }
    }

    private void OpenRoomFolder(TaskRoom room)
    {
        var path = Store.Workspace.RoomDirectory(room);
        try { Process.Start("explorer.exe", "\"" + path + "\""); } catch { }
    }

    // MARK: - Bottom entries

    private FrameworkElement UsageRow()
    {
        var active = _showUsageView.Value;
        var row = ViewKit.Row(7);
        var usageIcon = ViewKit.Icon("chart.bar.xaxis", 12, active ? "AppleBlueBrush" : "TextSecondaryBrush");
        usageIcon.FontWeight = FontWeights.Medium;
        row.Children.Add(usageIcon);
        row.Children.Add(ViewKit.Caption("用量统计", 12.5, active ? FontWeights.SemiBold : FontWeights.Regular,
            active ? "TextPrimaryBrush" : "TextSecondaryBrush"));
        row.Children.Add(ShellKit.Spacer());
        if (Store.TodayTotalTokens > 0)
        {
            row.Children.Add(ViewKit.Caption(FormatCompactTokens(Store.TodayTotalTokens), 10.5, FontWeights.Normal,
                "TextTertiaryBrush", monospacedDigits: true));
        }
        var button = ClickArea(row, new Thickness(10, 0, 10, 0), new Thickness(10, 0, 10, 0), radius: 9, height: 32);
        if (active) button.Background = ViewKit.Brush("SidebarRowSelectedFillBrush");
        ToolTipService.SetToolTip(button, "查看各模型与任务对话的 Token 用量及缓存命中率（⌘U）");
        button.MouseLeftButtonUp += (_, _) =>
        {
            _showGalaxyView.Value = false;
            _showUsageView.Value = !_showUsageView.Value;
        };
        return new Border { Margin = new Thickness(10, 0, 10, 0), Child = button };
    }

    private FrameworkElement GalaxyRow()
    {
        var active = _showGalaxyView.Value;
        var row = ViewKit.Row(7);
        var galaxyIcon = ViewKit.Icon("sparkles", 12, active ? "AppleBlueBrush" : "TextSecondaryBrush");
        galaxyIcon.FontWeight = FontWeights.Medium;
        row.Children.Add(galaxyIcon);
        row.Children.Add(ViewKit.Caption("记忆星图", 12.5, active ? FontWeights.SemiBold : FontWeights.Regular,
            active ? "TextPrimaryBrush" : "TextSecondaryBrush"));
        row.Children.Add(ShellKit.Spacer());
        if (Store.GalaxySnapshot.Nodes.Count > 0)
        {
            row.Children.Add(ViewKit.Caption(Store.GalaxySnapshot.Nodes.Count.ToString(CultureInfo.InvariantCulture),
                10.5, FontWeights.Normal, "TextTertiaryBrush", monospacedDigits: true));
        }
        var button = ClickArea(row, new Thickness(10, 0, 10, 0), new Thickness(10, 0, 10, 0), radius: 9, height: 32);
        if (active) button.Background = ViewKit.Brush("SidebarRowSelectedFillBrush");
        ToolTipService.SetToolTip(button, "打开银河记忆与文档检索星图（⌘G）");
        button.MouseLeftButtonUp += (_, _) =>
        {
            _showUsageView.Value = false;
            _showGalaxyView.Value = !_showGalaxyView.Value;
        };
        return new Border { Margin = new Thickness(10, 0, 10, 0), Child = button };
    }

    private FrameworkElement SettingsRow()
    {
        var row = ViewKit.Row(7);
        var gearIcon = ViewKit.Icon("gearshape", 12.5, "TextSecondaryBrush");
        gearIcon.FontWeight = FontWeights.Medium;
        row.Children.Add(gearIcon);
        row.Children.Add(ViewKit.Caption("设置", 12.5, FontWeights.Regular, "TextSecondaryBrush"));
        row.Children.Add(ShellKit.Spacer());
        var button = ClickArea(row, new Thickness(10, 0, 10, 0), new Thickness(10, 0, 10, 0), radius: 9, height: 34);
        ToolTipService.SetToolTip(button, "打开设置（通用、外观、AI 成员、记忆与 Skill、关于）");
        button.MouseLeftButtonUp += (_, _) => _onOpenSettings();
        var holder = new Border { Margin = new Thickness(10, 0, 10, 14), Child = button };
        return holder;
    }

    // MARK: - Helpers

    private static Border ClickArea(UIElement content, Thickness padding, Thickness margin,
        double radius = 10, double height = double.NaN)
    {
        var border = new Border
        {
            Background = Brushes.Transparent,
            CornerRadius = new CornerRadius(radius),
            Padding = padding,
            Margin = margin,
            Cursor = Cursors.Hand,
            Child = content
        };
        if (!double.IsNaN(height)) border.Height = height;
        return border;
    }

    private static Color WithAlpha(Color color, double opacity) =>
        Color.FromArgb((byte)Math.Round(opacity * 255), color.R, color.G, color.B);

    private static string ShortDate(DateTimeOffset date) => date.Date == DateTimeOffset.Now.Date
        ? date.ToString("HH:mm", CultureInfo.InvariantCulture)
        : date.ToString("MM/dd", CultureInfo.InvariantCulture);

    /// `UsageDashboardView.formatCompactTokens` — kept here because the dashboard view is not part of
    /// this file set and the sidebar needs the same formatting.
    internal static string FormatCompactTokens(long n)
    {
        if (n >= 1_000_000) return string.Format(CultureInfo.InvariantCulture, "{0:0.00}M", n / 1_000_000.0);
        if (n >= 1_000) return string.Format(CultureInfo.InvariantCulture, "{0:0.0}K", n / 1_000.0);
        return n.ToString(CultureInfo.InvariantCulture);
    }
}

/// `CrackerMiniGlyph` — the tiny cracker face inside the 新任务 capsule.
public sealed class CrackerMiniGlyph : FrameworkElement
{
    protected override void OnRender(DrawingContext context)
    {
        var primary = (SolidColorBrush)FindResource("TextPrimaryBrush");
        var stroke = new SolidColorBrush(WithAlpha(primary.Color, 0.86));
        var fill = new SolidColorBrush(WithAlpha(primary.Color, 0.88));

        var width = ActualWidth;
        var height = ActualHeight;
        // `.padding(1)` around the rounded square.
        var rect = new Rect(1, 1, width - 2, height - 2);
        var geometry = new RectangleGeometry(rect, 3.8, 3.8);
        context.DrawGeometry(null, new Pen(stroke, 1.35), geometry);

        // Two eye capsules 1.7 x 4.2, 2.6 apart, centred.
        var cx = width * 0.5;
        var cy = height * 0.5;
        var eyeWidth = 1.7;
        var eyeHeight = 4.2;
        var spacing = 2.6;
        var leftX = cx - eyeWidth - spacing / 2;
        var rightX = cx + spacing / 2;
        foreach (var x in new[] { leftX, rightX })
        {
            var eye = new Rect(x, cy - eyeHeight / 2, eyeWidth, eyeHeight);
            context.DrawRoundedRectangle(fill, null, eye, eyeWidth / 2, eyeWidth / 2);
        }
    }

    private static Color WithAlpha(Color color, double opacity) =>
        Color.FromArgb((byte)Math.Round(opacity * 255), color.R, color.G, color.B);
}

/// `SidebarRunningSpinner` — the 12pt blue arc that spins while a room runs.
public sealed class SidebarRunningSpinner : Grid
{
    private readonly RotateTransform _rotation = new(0);

    public SidebarRunningSpinner()
    {
        Width = 12;
        Height = 12;

        var track = new System.Windows.Shapes.Ellipse
        {
            Stroke = new SolidColorBrush(WithAlpha(ViewKit.Color("TextTertiaryBrush"), 0.28)),
            StrokeThickness = 1.6
        };
        Children.Add(track);

        // `Circle().trim(from: 0, to: 0.34)` — an arc spanning 122.4 degrees, round caps.
        const double radius = 5.2;
        const double sweep = 360.0 * 0.34;
        var startPoint = PointAt(new Point(6, 6), radius, -90);
        var endPoint = PointAt(new Point(6, 6), radius, -90 + sweep);
        var figure = new PathFigure(startPoint,
            [new ArcSegment(endPoint, new Size(radius, radius), sweep, sweep > 180, SweepDirection.Clockwise, false)],
            false);
        var arc = new System.Windows.Shapes.Path
        {
            Stroke = ViewKit.Brush("AppleBlueBrush"),
            StrokeThickness = 1.6,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            Data = new PathGeometry([figure]),
            RenderTransform = _rotation,
            RenderTransformOrigin = new Point(0.5, 0.5)
        };
        Children.Add(arc);

        Loaded += (_, _) =>
        {
            var spin = new System.Windows.Media.Animation.DoubleAnimation(0, 360, TimeSpan.FromSeconds(0.9))
            {
                RepeatBehavior = System.Windows.Media.Animation.RepeatBehavior.Forever
            };
            _rotation.BeginAnimation(RotateTransform.AngleProperty, spin);
        };
        Unloaded += (_, _) => _rotation.BeginAnimation(RotateTransform.AngleProperty, null);
    }

    private static Point PointAt(Point center, double radius, double degrees)
    {
        var radians = degrees * Math.PI / 180.0;
        return new Point(center.X + Math.Cos(radians) * radius, center.Y + Math.Sin(radians) * radius);
    }

    private static Color WithAlpha(Color color, double opacity) =>
        Color.FromArgb((byte)Math.Round(opacity * 255), color.R, color.G, color.B);
}
