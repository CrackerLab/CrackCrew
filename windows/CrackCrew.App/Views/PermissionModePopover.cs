using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// PermissionModePopover.swift — the Safe / Auto / Turbo execution-permission picker shown above the
/// composer pill. <see cref="Tint"/> is the static color helper the composer pill reuses.
/// </summary>
public sealed class PermissionModePopover : UserControl
{
    public PermissionModePopover(ExecutionPermissionMode selectedMode, Action<ExecutionPermissionMode> onSelect)
    {
        var column = ViewKit.Column(6);

        var title = ViewKit.Caption("执行权限与安全沙盒", 12, FontWeights.SemiBold, "TextPrimaryBrush");
        title.Margin = new Thickness(8, 4, 8, 0);
        column.Children.Add(title);

        foreach (var mode in new[] { ExecutionPermissionMode.Safe, ExecutionPermissionMode.Auto, ExecutionPermissionMode.Turbo })
        {
            var isSelected = selectedMode == mode;

            var icon = ViewKit.Icon(mode.IconName(), 13.5, BrushKeyOf(mode));
            icon.Width = 20;
            icon.Margin = new Thickness(0, 1, 0, 0);
            icon.VerticalAlignment = VerticalAlignment.Top;

            var header = ViewKit.Row(6);
            header.Children.Add(ViewKit.Caption(mode.ShortTitle(), 12.5, FontWeights.SemiBold, "TextPrimaryBrush"));
            header.Children.Add(ViewKit.Caption(mode.BadgeSubtitle(), 10.5, FontWeights.Normal, "TextTertiaryBrush"));

            var labels = ViewKit.Column(2);
            labels.Children.Add(header);
            labels.Children.Add(ViewKit.Body(mode.Description(), 11, FontWeights.Normal, "TextSecondaryBrush"));

            var row = ViewKit.Row(9);
            row.Children.Add(icon);
            row.Children.Add(labels);

            if (isSelected)
            {
                var check = ViewKit.Icon("checkmark", 11.5, "AppleBlueBrush");
                check.Margin = new Thickness(0, 2, 0, 0);
                check.VerticalAlignment = VerticalAlignment.Top;
                row.Children.Add(ViewKit.Spacer());
                row.Children.Add(check);
            }
            else
            {
                row.Children.Add(ViewKit.Spacer());
            }

            var button = PlainButton.Make(row, 10, () => onSelect(mode),
                automationName: mode.ShortTitle(),
                padding: new Thickness(9, 8, 9, 8),
                stretch: true);
            if (isSelected) button.Background = ViewKit.Brush("SidebarRowSelectedFillBrush");
            column.Children.Add(button);
        }

        var footnote = ViewKit.Body("注：agy 与 codex 均已接入原生沙盒参数；opencode 运行在当前任务目录。",
            10, FontWeights.Normal, "TextTertiaryBrush");
        footnote.Margin = new Thickness(8, 0, 8, 4);
        column.Children.Add(footnote);

        Content = new Border
        {
            Padding = new Thickness(8),
            Width = 316,
            Child = column
        };
    }

    /// `PermissionModePopover.tint(for:)` — the brush key the composer pill paints itself with.
    public static string Tint(ExecutionPermissionMode mode) => mode switch
    {
        ExecutionPermissionMode.Safe => "TextSecondaryBrush",
        ExecutionPermissionMode.Auto => "AppleBlueBrush",
        _ => "AppleOrangeBrush"
    };

    private static string BrushKeyOf(ExecutionPermissionMode mode) => Tint(mode);
}
