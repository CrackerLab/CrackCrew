using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;

namespace CrackCrew.App.Views;

/// <summary>
/// SwiftUI `Menu` — a labelled button that opens a popover list of actions. Items may carry a
/// leading checkmark (`Label(title, systemImage: "checkmark")` for the current value), act as
/// dividers (`Divider()`), or nest one level deep (`Menu("免费模型 (N)") { … }`).
/// </summary>
public sealed record MenuItemRow
{
    public string Title { get; init; } = "";
    public Action? Action { get; init; }
    public bool Checked { get; init; }
    public IReadOnlyList<MenuItemRow>? SubItems { get; init; }
    public bool IsDivider { get; init; }

    public static MenuItemRow Divider { get; } = new() { IsDivider = true };
}

public static class MenuPopover
{
    /// <summary>
    /// Opens the menu below `anchor` (`menuStyle(.borderlessButton)`). The popup closes on a click
    /// elsewhere or on Esc, exactly like an AppKit menu.
    /// </summary>
    public static Popup Show(FrameworkElement anchor, IReadOnlyList<MenuItemRow> items,
        PlacementMode placement = PlacementMode.Bottom)
    {
        var tracker = new OpenTracker();
        // Acting on any item, at any level, closes the whole menu first — an AppKit menu runs its
        // action as it dismisses.
        void Run(Action? action)
        {
            tracker.CloseAll();
            action?.Invoke();
        }
        var stack = BuildStack(items, Run,
            (cell, subItems) => tracker.Track(Popovers.Show(cell,
                Popovers.Surface(BuildStack(subItems, Run, null), new Thickness(4)), PlacementMode.Right)));
        var root = Popovers.Show(anchor, Popovers.Surface(stack, new Thickness(4)), placement);
        tracker.Track(root);
        return root;
    }

    /// Keeps every open level so one action can dismiss the menu as a whole.
    private sealed class OpenTracker
    {
        private readonly List<Popup> _open = [];

        public void Track(Popup popup)
        {
            _open.Add(popup);
            popup.Closed += (_, _) => _open.Remove(popup);
        }

        public void CloseAll()
        {
            foreach (var popup in _open.ToArray()) popup.IsOpen = false;
            _open.Clear();
        }
    }

    /// The rows of one menu level; `openNested` is null for a leaf level.
    private static SpacedPanel BuildStack(IReadOnlyList<MenuItemRow> items, Action<Action?> run,
        Action<Border, IReadOnlyList<MenuItemRow>>? openNested)
    {
        var stack = ViewKit.Column(1);
        stack.MinWidth = 190;
        foreach (var item in items)
        {
            if (item.IsDivider)
            {
                stack.Children.Add(new System.Windows.Shapes.Rectangle
                {
                    Height = 0.6,
                    Fill = ViewKit.Brush("HairlineBrush"),
                    Margin = new Thickness(8, 4, 8, 4)
                });
                continue;
            }

            var row = ViewKit.Row(6);

            // Leading checkmark column — reserved so every title lines up.
            var check = Icons.Element("checkmark", 10, ViewKit.Brush("TextPrimaryBrush"));
            check.Visibility = item.Checked ? Visibility.Visible : Visibility.Hidden;
            row.Children.Add(check);

            row.Children.Add(new TextBlock
            {
                Text = item.Title,
                FontSize = 12.5,
                Foreground = ViewKit.Brush("TextPrimaryBrush"),
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 0, 14, 0)
            });

            if (item.SubItems is not null)
            {
                row.Children.Add(ViewKit.Spacer());
                var chevron = Icons.Element("chevron.right", 9, ViewKit.Brush("TextTertiaryBrush"));
                chevron.Margin = new Thickness(0, 0, 2, 0);
                row.Children.Add(chevron);
            }

            var cell = new Border
            {
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(8, 6, 6, 6),
                Cursor = Cursors.Hand,
                Child = row
            };
            cell.MouseEnter += (_, _) => cell.Background = ViewKit.Brush("SidebarRowHoverFillBrush");
            cell.MouseLeave += (_, _) => cell.Background = null;
            if (item.SubItems is { } subItems && openNested is not null)
            {
                cell.MouseEnter += (_, _) => openNested(cell, subItems);
            }
            else if (item.Action is not null)
            {
                var action = item.Action;
                cell.MouseLeftButtonUp += (_, _) => run(action);
            }
            stack.Children.Add(cell);
        }
        return stack;
    }
}
