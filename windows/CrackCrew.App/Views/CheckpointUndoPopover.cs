using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// CheckpointUndoPopover.swift — the preview of the last round's file changes with the two undo modes.
/// </summary>
public sealed class CheckpointUndoPopover : StoreView
{
    private readonly Binding<bool> _isPresented;
    private readonly SpacedPanel _stack = ViewKit.Column(10);

    public CheckpointUndoPopover(OrchestratorStore store, Binding<bool> isPresented) : base(store)
    {
        _isPresented = isPresented;
        Width = 308;
        Content = new Border { Padding = new Thickness(12), Child = _stack };
    }

    protected override bool RefreshesOn(string? propertyName) => propertyName is null
        || propertyName is nameof(OrchestratorStore.IsLoadingCheckpointPreview)
            or nameof(OrchestratorStore.IsUndoingInCurrentRoom)
            or "CheckpointPreviewValue"
            or nameof(OrchestratorStore.Rooms) or nameof(OrchestratorStore.SelectedRoomId);

    protected override void Update()
    {
        _stack.Children.Clear();
        var checkpoint = Store.CurrentCheckpointPreview;
        var preview = checkpoint?.Files.Changes.ToList() ?? [];
        var actor = checkpoint is { } existing ? Store.UndoAttributionName(existing) : null;

        var header = ViewKit.Row(6);
        var icon = ViewKit.Icon("clock.arrow.circlepath", 12, "AppleBlueBrush");
        icon.FontWeight = FontWeights.SemiBold;
        header.Children.Add(icon);
        header.Children.Add(ViewKit.Caption("检查点回退", 12.5, FontWeights.SemiBold, "TextPrimaryBrush"));
        header.Children.Add(ShellKit.Spacer());
        if (!string.IsNullOrEmpty(actor))
        {
            header.Children.Add(Pill(actor!, 10, FontWeights.Medium, "TextSecondaryBrush",
                ViewKit.Color("SubtlePillFillBrush"), 1.0, new Thickness(6.5, 2, 6.5, 2)));
        }
        _stack.Children.Add(header);

        if (preview.Count == 0)
        {
            var message = Store.IsLoadingCheckpointPreview
                ? "正在读取上一轮文件改动明细…"
                : "没有可回退的检查点。";
            _stack.Children.Add(new Border
            {
                Padding = new Thickness(0, 4, 0, 4),
                Child = ViewKit.Caption(message, 11, FontWeights.Normal, "TextTertiaryBrush")
            });
        }
        else
        {
            var section = ViewKit.Column(5);
            section.Children.Add(ViewKit.Caption($"即将回退以下 {preview.Count} 处文件改动：", 11, FontWeights.Normal,
                "TextSecondaryBrush"));

            var changes = new StackPanel();
            foreach (var change in preview)
            {
                changes.Children.Add(ChangeRow(change));
            }
            section.Children.Add(new ScrollViewer
            {
                Content = changes,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                MaxHeight = 140
            });
            _stack.Children.Add(section);
        }

        _stack.Children.Add(new Separator());

        var actions = ViewKit.Column(6);
        var undoAll = ViewKit.Row(6);
        var undoIcon = ViewKit.Icon("arrow.uturn.backward.circle.fill", 12, "TextPrimaryBrush");
        undoIcon.Foreground = Brushes.White;
        undoAll.Children.Add(undoIcon);
        undoAll.Children.Add(ViewKit.Caption("撤回文件 + 本轮对话", 12, FontWeights.SemiBold, "TextPrimaryBrush"));
        undoAll.HorizontalAlignment = HorizontalAlignment.Center;
        var undoAllButton = new Border
        {
            Background = ViewKit.Brush("UserBubbleBlueBrush"),
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(0, 7, 0, 7),
            Cursor = Cursors.Hand,
            Child = undoAll
        };
        undoAllButton.MouseLeftButtonUp += (_, _) =>
        {
            if (checkpoint is null || Store.IsUndoingInCurrentRoom) return;
            _isPresented.Value = false;
            Store.UndoLastRoundInCurrentRoom(checkpoint, includeChatTurn: true);
        };
        actions.Children.Add(undoAllButton);

        var filesOnlyLabel = ViewKit.Caption("仅撤回文件改动（保留聊天记录）", 11.5, FontWeights.Medium, "TextPrimaryBrush");
        filesOnlyLabel.TextAlignment = TextAlignment.Center;
        var filesOnlyButton = new Border
        {
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(0, 6.5, 0, 6.5),
            Cursor = Cursors.Hand,
            Child = filesOnlyLabel
        };
        filesOnlyButton.MouseLeftButtonUp += (_, _) =>
        {
            if (checkpoint is null || Store.IsUndoingInCurrentRoom) return;
            _isPresented.Value = false;
            Store.UndoLastRoundInCurrentRoom(checkpoint);
        };
        actions.Children.Add(filesOnlyButton);

        actions.Children.Add(ViewKit.Body("回退后将自动同步刷新记忆星图与右侧任务摘要。", 10, FontWeights.Normal,
            "TextTertiaryBrush"));
        _stack.Children.Add(actions);
    }

    private FrameworkElement ChangeRow(WorkspaceHistory.Change change)
    {
        var badge = UndoChangeBadge(change.Kind);
        var badgeText = ViewKit.Caption(badge.Label, 9.5, FontWeights.SemiBold, "TextPrimaryBrush");
        badgeText.Foreground = new SolidColorBrush(badge.Color);
        var badgePill = new Border
        {
            Background = new SolidColorBrush(WithAlpha(badge.Color, 0.13)),
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(5.5, 1.5, 5.5, 1.5),
            Child = badgeText
        };

        var name = ViewKit.Caption(System.IO.Path.GetFileName(change.Path), 11.5, FontWeights.Medium, "TextPrimaryBrush");
        name.TextTrimming = TextTrimming.CharacterEllipsis;
        name.VerticalAlignment = VerticalAlignment.Center;
        ToolTipService.SetToolTip(name, change.Path);

        var row = ViewKit.Row(7);
        row.Children.Add(badgePill);
        row.Children.Add(name);
        row.Children.Add(ShellKit.Spacer());

        return new Border
        {
            Background = new SolidColorBrush(WithAlpha(ViewKit.Color("SubtlePillFillBrush"), 0.6)),
            CornerRadius = new CornerRadius(7),
            Padding = new Thickness(7, 4.5, 7, 4.5),
            Child = row
        };
    }

    private static (string Label, Color Color) UndoChangeBadge(WorkspaceHistory.ChangeKind kind) => kind switch
    {
        WorkspaceHistory.ChangeKind.Added => ("删除新建", ViewKit.Color("AppleRedBrush")),
        WorkspaceHistory.ChangeKind.Modified => ("恢复旧版", ViewKit.Color("AppleBlueBrush")),
        _ => ("找回已删", ViewKit.Color("AppleGreenBrush"))
    };

    private static Border Pill(string text, double size, FontWeight weight, string brushKey, Color fill,
        double fillOpacity, Thickness padding)
    {
        var pill = new Border
        {
            Background = new SolidColorBrush(WithAlpha(fill, fillOpacity)),
            CornerRadius = new CornerRadius(9),
            Padding = padding,
            VerticalAlignment = VerticalAlignment.Center
        };
        pill.Child = ViewKit.Caption(text, size, weight, brushKey);
        return pill;
    }

    private static Color WithAlpha(Color color, double opacity) =>
        Color.FromArgb((byte)Math.Round(opacity * 255), color.R, color.G, color.B);
}
