using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// RoomTodoOverlay.swift — the floating task card at the top trailing corner: a collapsed progress
/// pill and the expanded progress board with the per-step toggle / dispatch rows. The todo list is
/// re-read from the store on every update (the parent passes the initial snapshot).
/// </summary>
public sealed class FloatingTodoOverlayView : StoreView
{
    private readonly Guid _roomId;
    private readonly IReadOnlyList<TaskTodoItem> _initialTodos;
    private readonly Binding<bool> _isExpanded;

    private Guid? _hoveredRowId;
    private System.Windows.Shapes.Rectangle? _progressFill;
    private double _progressTrackWidth;

    public FloatingTodoOverlayView(Guid roomId, IReadOnlyList<TaskTodoItem> todos, OrchestratorStore store,
        Binding<bool> isExpanded) : base(store)
    {
        _roomId = roomId;
        _initialTodos = todos;
        _isExpanded = isExpanded;
    }

    private IReadOnlyList<TaskTodoItem> Todos =>
        Store.Rooms.FirstOrDefault(room => room.Id == _roomId)?.Todos ?? _initialTodos;

    private int DoneCount(IReadOnlyList<TaskTodoItem> todos)
        => todos.Count(item => item.Status == TodoItemStatus.Done);

    private double Progress(IReadOnlyList<TaskTodoItem> todos)
        => todos.Count == 0 ? 0 : (double)DoneCount(todos) / todos.Count;

    private bool AllDone(IReadOnlyList<TaskTodoItem> todos) => todos.Count > 0 && DoneCount(todos) == todos.Count;

    private TaskTodoItem? ActiveItem(IReadOnlyList<TaskTodoItem> todos)
        => todos.FirstOrDefault(item => item.Status == TodoItemStatus.InProgress)
           ?? todos.FirstOrDefault(item => item.Status == TodoItemStatus.Pending)
           ?? todos.LastOrDefault();

    protected override void Update()
    {
        var todos = Todos;
        if (_isExpanded.Value) Content = ExpandedCard(todos);
        else Content = CollapsedPill(todos);

        if (_progressFill is { } fill && _progressTrackWidth > 0)
        {
            var progress = Progress(todos);
            fill.Width = Math.Max(progress > 0 ? 6 : 0, _progressTrackWidth * progress);
        }
    }

    // MARK: - Collapsed pill

    private FrameworkElement CollapsedPill(IReadOnlyList<TaskTodoItem> todos)
    {
        var row = ViewKit.Row(7);

        row.Children.Add(ProgressRing(15, Progress(todos), AllDone(todos)));

        var count = ViewKit.Caption($"{DoneCount(todos)}/{todos.Count}", 11, FontWeights.SemiBold,
            AllDone(todos) ? "AppleGreenBrush" : "TextPrimaryBrush", monospacedDigits: true);
        row.Children.Add(count);

        var active = ActiveItem(todos);
        if (active is { } item && !AllDone(todos))
        {
            row.Children.Add(ViewKit.Caption(item.Title, 11.5, FontWeights.Medium, "TextSecondaryBrush",
                maxWidth: 156));
            if (item.AssigneeHandle is { } handle && handle.Length > 0)
            {
                row.Children.Add(new Border
                {
                    Background = new SolidColorBrush(WithAlpha(ViewKit.Color("AppleBlueBrush"), 0.12)),
                    CornerRadius = new CornerRadius(999),
                    Padding = new Thickness(5, 1.5, 5, 1.5),
                    VerticalAlignment = VerticalAlignment.Center,
                    Child = ViewKit.Caption($"@{handle}", 10, FontWeights.Medium, "AppleBlueBrush")
                });
            }
        }
        else if (AllDone(todos))
        {
            row.Children.Add(ViewKit.Caption("任务全部完成", 11.5, FontWeights.Medium, "AppleGreenBrush"));
        }

        row.Children.Add(ViewKit.Icon("chevron.down", 8.5, "TextTertiaryBrush"));

        var pill = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(11, 0, 11, 0),
            Height = 30,
            Child = row
        };
        row.VerticalAlignment = VerticalAlignment.Center;

        return PlainButton.Make(pill, 999, () => _isExpanded.Value = true,
            automationName: "任务进度板",
            toolTip: "点击展开任务进度板（同步自 notes/TODO.md）");
    }

    // MARK: - Expanded card

    private FrameworkElement ExpandedCard(IReadOnlyList<TaskTodoItem> todos)
    {
        var allDone = AllDone(todos);
        var doneCount = DoneCount(todos);

        var header = ViewKit.Row(7);
        header.Children.Add(ViewKit.Icon(allDone ? "checkmark.circle.fill" : "checklist", 12,
            allDone ? "AppleGreenBrush" : "AppleBlueBrush"));
        header.Children.Add(ViewKit.Caption("任务进度", 12.5, FontWeights.SemiBold, "TextPrimaryBrush"));
        header.Children.Add(ViewKit.Caption($"{doneCount} / {todos.Count}", 11, FontWeights.Medium,
            allDone ? "AppleGreenBrush" : "TextSecondaryBrush", monospacedDigits: true));
        header.Children.Add(ViewKit.Spacer());

        var collapseContent = ViewKit.Row(3);
        collapseContent.Children.Add(ViewKit.Caption("收起", 10.5, FontWeights.Medium, "TextSecondaryBrush"));
        collapseContent.Children.Add(ViewKit.Icon("chevron.up", 9, "TextSecondaryBrush"));
        var collapse = PlainButton.Make(new Border
        {
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            CornerRadius = new CornerRadius(999),
            Padding = new Thickness(7, 3, 7, 3),
            Child = collapseContent
        }, 999, () => _isExpanded.Value = false,
            automationName: "收起",
            toolTip: "收起为右上角小胶囊（不会清除进度）");
        header.Children.Add(collapse);

        var more = PlainButton.Make(ViewKit.Icon("ellipsis", 10.5, "TextTertiaryBrush"), 11,
            null, automationName: "更多进度板操作", toolTip: "更多进度板操作");
        more.Click += (_, _) => ShowTodoMenu(more);
        more.Width = 22;
        more.Height = 22;
        header.Children.Add(more);

        var track = new Grid { Height = 4 };
        track.Children.Add(new System.Windows.Shapes.Rectangle
        {
            Fill = ViewKit.Brush("SubtlePillFillBrush"),
            RadiusX = 2,
            RadiusY = 2
        });
        _progressFill = new System.Windows.Shapes.Rectangle
        {
            Fill = ViewKit.Brush(allDone ? "AppleGreenBrush" : "AppleBlueBrush"),
            RadiusX = 2,
            RadiusY = 2,
            HorizontalAlignment = HorizontalAlignment.Left
        };
        track.Children.Add(_progressFill);
        track.SizeChanged += (_, _) =>
        {
            _progressTrackWidth = track.ActualWidth;
            if (_progressFill is { } fill)
            {
                var progress = Progress(Todos);
                fill.Width = Math.Max(progress > 0 ? 6 : 0, _progressTrackWidth * progress);
            }
        };

        var steps = ViewKit.Column(4);
        foreach (var item in todos)
        {
            steps.Children.Add(TodoRow(item));
        }

        var column = ViewKit.Column(8);
        column.Children.Add(header);
        column.Children.Add(track);
        column.Children.Add(new ScrollViewer
        {
            MaxHeight = 230,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = steps
        });

        return new Border
        {
            Style = ViewKit.Resource<Style>("GlassCard"),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(12),
            Width = 304,
            HorizontalAlignment = HorizontalAlignment.Left,
            Child = column
        };
    }

    private void ShowTodoMenu(FrameworkElement anchor)
    {
        var itemRow = ViewKit.Row(7);
        itemRow.Children.Add(ViewKit.Icon("trash", 12, "AppleRedBrush"));
        itemRow.Children.Add(ViewKit.Caption("清空任务进度板", 12, FontWeights.Normal, "AppleRedBrush"));
        var item = PlainButton.Make(itemRow, 6, () =>
        {
            _isExpanded.Value = false;
            Store.DismissRoomTodos(_roomId);
        }, automationName: "清空任务进度板", padding: new Thickness(10, 5, 10, 5), stretch: true);

        var surface = new Border
        {
            Background = ViewKit.Brush("GlassMaterialBrush"),
            BorderBrush = ViewKit.Brush("HairlineBrush"),
            BorderThickness = new Thickness(0.5),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(4),
            Child = item
        };
        var popup = new Popup
        {
            PlacementTarget = anchor,
            Placement = PlacementMode.Bottom,
            StaysOpen = false,
            AllowsTransparency = true,
            PopupAnimation = PopupAnimation.Fade,
            Child = surface
        };
        popup.IsOpen = true;
    }

    // MARK: - Steps

    private FrameworkElement TodoRow(TaskTodoItem item)
    {
        var isDone = item.Status == TodoItemStatus.Done;
        var isProgress = item.Status == TodoItemStatus.InProgress;
        var isHovered = _hoveredRowId == item.Id;
        var roomBusy = Store.AnyAgentBusyInCurrentRoom;

        FrameworkElement statusGlyph = isProgress
            ? new AppleStatusDot { Color = ViewKit.Color("AppleBlueBrush"), IsActive = true, Size = 7 }
            : ViewKit.Icon(isDone ? "checkmark.circle.fill" : "circle", isDone ? 13.5 : 13,
                isDone ? "AppleGreenBrush" : "TextTertiaryBrush");
        statusGlyph.Width = 16;
        statusGlyph.Height = 16;
        statusGlyph.VerticalAlignment = VerticalAlignment.Center;
        statusGlyph.HorizontalAlignment = HorizontalAlignment.Center;
        var toggle = PlainButton.Make(statusGlyph, 8,
            () => Store.ToggleTodoItemStatus(item.Id, _roomId),
            automationName: isDone ? "标记为未完成" : "标记为已完成",
            toolTip: isDone ? "标记为未完成" : "标记为已完成",
            padding: new Thickness(0));

        var title = new TextBlock
        {
            Text = item.Title,
            FontSize = 11.5,
            FontWeight = isProgress ? FontWeights.SemiBold : FontWeights.Regular,
            Foreground = ViewKit.Brush(isDone ? "TextTertiaryBrush" : "TextPrimaryBrush"),
            TextWrapping = TextWrapping.Wrap,
            MaxHeight = 34, // lineLimit(2)
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center
        };
        if (isDone) title.TextDecorations = System.Windows.TextDecorations.Strikethrough;

        var row = ViewKit.Row(8);
        row.Children.Add(toggle);
        row.Children.Add(title);

        if (isHovered && !isDone && !roomBusy)
        {
            var dispatchContent = ViewKit.Row(3);
            dispatchContent.Children.Add(ViewKit.Icon("play.fill", 8, "TextSecondaryBrush"));
            dispatchContent.Children.Add(ViewKit.Caption("执行", 10, FontWeights.SemiBold, "TextSecondaryBrush"));
            foreach (var child in dispatchContent.Children)
            {
                if (child is TextBlock text) text.Foreground = Brushes.White;
            }
            var dispatchPill = new Border
            {
                Background = ViewKit.Brush("UserBubbleBlueBrush"),
                CornerRadius = new CornerRadius(999),
                Padding = new Thickness(7, 3, 7, 3),
                Child = dispatchContent
            };
            var dispatch = PlainButton.Make(dispatchPill, 999, () => Store.DispatchTodoItem(item, _roomId),
                automationName: "立即派发",
                toolTip: item.AssigneeHandle is { } handle
                    ? $"立即派给 @{handle} 执行这一步"
                    : "立即派给当前总控执行这一步");
            dispatch.VerticalAlignment = VerticalAlignment.Center;
            row.Children.Add(dispatch);
        }
        else if (item.AssigneeHandle is { } assignee && assignee.Length > 0)
        {
            var chip = ViewKit.Row(3.5);
            if (Store.FindAgentByHandle(assignee) is { } agent)
            {
                chip.Children.Add(new ModelBrandAvatarView(agent, agent.Name, 13));
            }
            chip.Children.Add(ViewKit.Caption($"@{assignee}", 10, FontWeights.Medium,
                isDone ? "TextTertiaryBrush" : "TextSecondaryBrush"));
            row.Children.Add(new Border
            {
                Background = ViewKit.Brush("SubtlePillFillBrush"),
                CornerRadius = new CornerRadius(999),
                Padding = new Thickness(5.5, 2, 5.5, 2),
                VerticalAlignment = VerticalAlignment.Center,
                Child = chip
            });
        }

        var surface = new Border
        {
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(8, 6, 8, 6),
            Child = row
        };
        surface.Background = isProgress
            ? new SolidColorBrush(WithAlpha(ViewKit.Color("AppleBlueBrush"), ViewKit.IsDark ? 0.12 : 0.08))
            : isHovered ? ViewKit.Brush("SidebarRowHoverFillBrush") : Brushes.Transparent;

        surface.MouseEnter += (_, _) =>
        {
            _hoveredRowId = item.Id;
            Update();
        };
        surface.MouseLeave += (_, _) =>
        {
            if (_hoveredRowId == item.Id)
            {
                _hoveredRowId = null;
                Update();
            }
        };
        return surface;
    }

    // MARK: - Progress ring

    private FrameworkElement ProgressRing(double size, double progress, bool allDone)
    {
        var stroke = 2.2;
        var radius = (size - stroke) / 2;
        var center = size / 2;

        var ring = new Grid { Width = size, Height = size };
        ring.Children.Add(new System.Windows.Shapes.Ellipse
        {
            Stroke = ViewKit.Brush("SubtlePillFillBrush"),
            StrokeThickness = stroke
        });

        if (progress > 0)
        {
            // `Circle().trim(from: 0, to: progress).rotationEffect(.degrees(-90))`
            var endAngle = Math.PI * 2 * Math.Min(1, progress);
            var endPoint = new Point(center + radius * Math.Cos(endAngle), center + radius * Math.Sin(endAngle));
            var figure = new PathFigure(new Point(center, center - radius),
            [
                new ArcSegment(endPoint, new Size(radius, radius), 0, endAngle > Math.PI, SweepDirection.Clockwise, true)
            ], false);
            var geometry = new PathGeometry([figure]);
            ring.Children.Add(new System.Windows.Shapes.Path
            {
                Stroke = ViewKit.Brush(allDone ? "AppleGreenBrush" : "AppleBlueBrush"),
                StrokeThickness = stroke,
                StrokeStartLineCap = PenLineCap.Round,
                StrokeEndLineCap = PenLineCap.Round,
                Data = geometry,
                RenderTransform = new RotateTransform(-90, center, center)
            });
        }

        if (allDone)
        {
            ring.Children.Add(new TextBlock
            {
                Text = Icons.Glyph("checkmark"),
                FontFamily = (FontFamily)Application.Current.FindResource("IconFontFamily"),
                FontSize = 7,
                FontWeight = FontWeights.Bold,
                Foreground = ViewKit.Brush("AppleGreenBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            });
        }

        return ring;
    }

    private static Color WithAlpha(Color color, double opacity) => Color.FromArgb(
        (byte)Math.Round(color.A * opacity), color.R, color.G, color.B);
}
