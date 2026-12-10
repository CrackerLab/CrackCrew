using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;

using System.Windows.Shell;

namespace CrackCrew.App;

/// <summary>
/// `.sheet(isPresented:)` — a modal window with no caption of its own, hosting one view control.
/// The content fills the window; size it through the control's `MinWidth` / `MinHeight` / `MaxHeight`.
/// </summary>
public sealed class SheetWindow : Window
{
    private readonly Action? _onClosed;

    public SheetWindow(UIElement content, string title = "CrackCrew", Action? onClosed = null)
    {
        _onClosed = onClosed;
        Title = title;
        WindowStyle = WindowStyle.None;
        ResizeMode = ResizeMode.CanResizeWithGrip;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        ShowInTaskbar = false;
        ShowActivated = true;
        AcrylicWindow.SetEnabled(this, false);
        Background = (Brush)Application.Current.FindResource("SheetBackgroundBrush");

        var chrome = new WindowChrome
        {
            CaptionHeight = 36,
            ResizeBorderThickness = new Thickness(6),
            GlassFrameThickness = new Thickness(-1),
            CornerRadius = new CornerRadius(0),
            UseAeroCaptionButtons = false
        };
        WindowChrome.SetWindowChrome(this, chrome);

        // The sheet's own close button: the window has no system caption.
        var close = new Button
        {
            Style = (Style)Application.Current.FindResource("GhostIconButton"),
            Content = Icons.Element("xmark", 14),
            Width = 34,
            Height = 28,
            IsCancel = true
        };
        close.Click += (_, _) => Close();
        System.Windows.Automation.AutomationProperties.SetName(close, "关闭");
        var chromeBar = new Grid { Height = 36, Margin = new Thickness(0, 0, 10, 0) };
        chromeBar.HorizontalAlignment = HorizontalAlignment.Right;
        chromeBar.VerticalAlignment = VerticalAlignment.Top;
        chromeBar.Children.Add(close);
        Panel.SetZIndex(chromeBar, 1);

        var root = new Grid();
        root.Children.Add(content);
        root.Children.Add(chromeBar);
        Content = root;

        SizeToContent = SizeToContent.WidthAndHeight;
        Closed += (_, _) => _onClosed?.Invoke();
    }
}

/// <summary>
/// `.popover` — an ephemeral, non-modal surface anchored to a control. It closes itself when the
/// user clicks elsewhere or presses Esc (`isDismissed`), which is the SwiftUI popover behaviour.
/// </summary>
public static class Popovers
{
    /// Shows `content` below `target`, left edges aligned. Returns the popup; it closes on dismiss.
    public static Popup Show(FrameworkElement target, UIElement content, PlacementMode placement = PlacementMode.Bottom)
    {
        var popup = new Popup
        {
            PlacementTarget = target,
            Placement = placement,
            StaysOpen = false,
            AllowsTransparency = true,
            PopupAnimation = PopupAnimation.Fade,
            Focusable = false
        };
        if (content is FrameworkElement element && element.Width is double.NaN && element.MinWidth is 0)
        {
            element.MinWidth = Math.Max(0, target.ActualWidth);
            element.MaxWidth = Math.Max(360, SystemParameters.WorkArea.Width - 48);
            element.MaxHeight = Math.Max(240, SystemParameters.WorkArea.Height - 160);
        }
        popup.Child = content;
        popup.Opened += (_, _) =>
        {
            // The first focusable control inside takes keyboard focus, as a sheet's first field does.
            var first = FindFocusable(content);
            if (first is not null) first.Focus();
        };
        popup.IsOpen = true;
        return popup;
    }

    /// The standard popover surface: rounded glass card with a drop shadow.
    public static Border Surface(UIElement content, Thickness padding)
    {
        var card = new Border
        {
            Background = (Brush)Application.Current.FindResource("GlassMaterialBrush"),
            BorderBrush = (Brush)Application.Current.FindResource("GlassRimBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(14),
            Padding = padding,
            Effect = new System.Windows.Media.Effects.DropShadowEffect
            {
                BlurRadius = 28,
                ShadowDepth = 8,
                Opacity = 0.28,
                Color = Colors.Black
            }
        };
        card.Child = content;
        return card;
    }

    private static FrameworkElement? FindFocusable(DependencyObject root)
    {
        foreach (var child in LogicalTreeHelper.GetChildren(root))
        {
            if (child is FrameworkElement { Focusable: true, IsEnabled: true } element
                && element is not TextBlock && element is not ScrollViewer && element is not Border)
            {
                return element;
            }
            if (child is DependencyObject branch && FindFocusable(branch) is { } nested) return nested;
        }
        return null;
    }
}
