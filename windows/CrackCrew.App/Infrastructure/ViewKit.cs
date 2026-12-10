using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Media.Animation;
using System.Windows.Documents;
using System.Windows.Media;

namespace CrackCrew.App;

/// <summary>
/// Small builders shared by the views, named after the SwiftUI modifiers they stand in for. Sizes are
/// the Swift point values unchanged: WPF device-independent units are points.
/// </summary>
public static class ViewKit
{
    public static Brush Brush(string resourceKey)
        => (Brush)Application.Current.FindResource(resourceKey) ?? Brushes.Transparent;

    public static Color Color(string resourceKey)
        => Brush(resourceKey) is SolidColorBrush solid ? solid.Color : Colors.Transparent;

    public static T Resource<T>(string resourceKey) => (T)Application.Current.FindResource(resourceKey);

    /// <summary>
    /// `Text(...).font(.system(size:weight:)).foregroundColor(...)` — one line, trimmed at the end
    /// when it does not fit (the default `lineLimit(1)` + `.truncationMode(.tail)`).
    /// </summary>
    public static TextBlock Caption(string text, double size, FontWeight weight, string brushKey,
        double maxWidth = double.PositiveInfinity, bool monospacedDigits = false, double marginLeft = 0)
    {
        var block = new TextBlock
        {
            Text = text,
            FontSize = size,
            FontWeight = weight,
            Foreground = Brush(brushKey),
            Margin = new Thickness(marginLeft, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        if (!double.IsInfinity(maxWidth)) block.MaxWidth = maxWidth;
        if (monospacedDigits) Typography.SetNumeralAlignment(block, FontNumeralAlignment.Tabular);
        return block;
    }

    /// <summary>Multi-line `Text` that wraps.</summary>
    public static TextBlock Body(string text, double size, FontWeight weight, string brushKey, TextAlignment alignment = TextAlignment.Left)
        => new()
        {
            Text = text,
            FontSize = size,
            FontWeight = weight,
            Foreground = Brush(brushKey),
            TextWrapping = TextWrapping.Wrap,
            TextAlignment = alignment
        };

    /// <summary>`Image(systemName:)` — see <see cref="Icons.Element"/>.</summary>
    public static TextBlock Icon(string symbolName, double size = 14, string brushKey = "TextSecondaryBrush")
        => Icons.Element(symbolName, size, Brush(brushKey));

    /// <summary>`Button(label).buttonStyle(.plain)` with a text label: no chrome unless a fill is given.</summary>
    public static Button TextButton(string text, double size, FontWeight weight, string brushKey, Thickness padding,
        Brush? fill = null)
    {
        var button = new Button
        {
            Style = fill is null ? Resource<Style>("QuietButton") : Resource<Style>("AccentButton"),
            Content = text,
            FontSize = size,
            FontWeight = weight,
            Foreground = Brush(brushKey),
            Padding = padding,
            VerticalAlignment = VerticalAlignment.Center,
            Cursor = System.Windows.Input.Cursors.Hand
        };
        if (fill is not null) button.Background = fill;
        return button;
    }

    /// <summary>`Button { } label: { Image(systemName:) }` — a round, chrome-less icon button.</summary>
    public static Button IconButton(string symbolName, string automationName, double size = 14,
        string brushKey = "TextSecondaryBrush", double width = 28, double height = 28, Brush? fill = null)
    {
        var button = new Button
        {
            Style = Resource<Style>("GhostIconButton"),
            Content = Icons.Element(symbolName, size, Brush(brushKey)),
            Width = width,
            Height = height,
            Cursor = System.Windows.Input.Cursors.Hand,
            ToolTip = automationName
        };
        System.Windows.Automation.AutomationProperties.SetName(button, automationName);
        if (fill is not null) button.Background = fill;
        return button;
    }

    /// <summary>`Rectangle().fill(GlassTheme.hairline(scheme)).frame(width: 0.5, height: h)`.</summary>
    public static System.Windows.Shapes.Rectangle Hairline(double height, Thickness? margin = null)
        => new()
        {
            Width = 1,
            Height = height,
            Fill = Brush("HairlineBrush"),
            Margin = margin ?? new Thickness(0),
            SnapsToDevicePixels = true
        };

    /// <summary>`HStack(spacing:)`.</summary>
    public static SpacedPanel Row(double spacing = 0) => new(Orientation.Horizontal, spacing);

    /// <summary>`VStack(spacing:)`.</summary>
    public static SpacedPanel Column(double spacing = 0) => new(Orientation.Vertical, spacing);

    /// <summary>`Spacer()` — stretches, pushing the siblings apart. `SpacedPanel` honours it.
    /// Layout rounding is off: at fractional DPI scaling it would inflate the 1×1 probe size and the
    /// panel would no longer recognise the element as a spacer.</summary>
    public static FrameworkElement Spacer()
        => new Border
        {
            Width = 1,
            Height = 1,
            UseLayoutRounding = false,
            SnapsToDevicePixels = false,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch
        };

    /// <summary>
    /// Fades `element` in (`.transition(.opacity)`); a fade-out collapses it when it ends. Views call
    /// this for the show/hide toggles that SwiftUI animates.
    /// </summary>
    public static void Fade(FrameworkElement element, bool visible, double seconds = 0.2, Action? onDone = null)
    {
        var animation = new DoubleAnimation(visible ? 1 : 0, TimeSpan.FromSeconds(seconds))
        {
            EasingFunction = new QuadraticEase()
        };
        element.BeginAnimation(UIElement.OpacityProperty, null);
        element.Opacity = visible ? 0 : 1;
        element.Visibility = Visibility.Visible;
        animation.Completed += (_, _) =>
        {
            if (!visible) element.Visibility = Visibility.Collapsed;
            onDone?.Invoke();
        };
        element.BeginAnimation(UIElement.OpacityProperty, animation);
    }

    /// <summary>True when the dark theme is the one in effect (`@Environment(\.colorScheme) == .dark`).</summary>
    public static bool IsDark => App.LoadAppearance().IsDark();
}

/// <summary>
/// A `VStack`/`HStack` with spacing: lines the children up on one axis with a fixed gap, gives each
/// its desired size on that axis, and divides the remaining space among `Spacer()` children.
/// </summary>
public sealed class SpacedPanel(Orientation orientation, double spacing) : Panel
{
    public Orientation Orientation { get; } = orientation;
    public double Spacing { get; } = spacing;

    protected override Size MeasureOverride(Size availableSize)
    {
        var horizontal = Orientation == Orientation.Horizontal;
        var limit = horizontal ? availableSize.Width : availableSize.Height;
        if (double.IsInfinity(limit)) limit = double.PositiveInfinity;

        var used = 0.0;
        var stretchers = 0;
        foreach (UIElement child in Children)
        {
            if (IsSpacer(child)) { stretchers++; continue; }
            child.Measure(availableSize);
            used += SizeOf(child.DesiredSize) + Spacing;
        }
        used = Math.Max(0, used - Spacing);
        var rest = double.IsInfinity(limit) ? 0 : Math.Max(0, limit - used);
        var share = stretchers > 0 ? rest / stretchers : 0;
        foreach (UIElement child in Children)
        {
            if (!IsSpacer(child)) continue;
            child.Measure(horizontal ? new Size(share, availableSize.Height) : new Size(availableSize.Width, share));
        }
        var along = used + (stretchers > 0 ? rest : 0);
        var across = 0.0;
        foreach (UIElement child in Children)
        {
            var size = child.DesiredSize;
            across = Math.Max(across, horizontal ? size.Height : size.Width);
        }
        return horizontal ? new Size(along, across) : new Size(across, along);
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        var horizontal = Orientation == Orientation.Horizontal;
        var along = horizontal ? finalSize.Width : finalSize.Height;
        var used = 0.0;
        var stretchers = 0;
        foreach (UIElement child in Children)
        {
            if (IsSpacer(child)) { stretchers++; continue; }
            used += SizeOf(child.DesiredSize) + Spacing;
        }
        used = Math.Max(0, used - Spacing);
        var share = stretchers > 0 ? Math.Max(0, along - used) / stretchers : 0;
        var offset = 0.0;
        var first = true;
        foreach (UIElement child in Children)
        {
            if (!first) offset += Spacing;
            first = false;
            var length = IsSpacer(child) ? share : SizeOf(child.DesiredSize);
            child.Arrange(horizontal ? new Rect(offset, 0, length, finalSize.Height) : new Rect(0, offset, finalSize.Width, length));
            offset += length;
        }
        return finalSize;
    }

    private double SizeOf(Size size) => Orientation == Orientation.Horizontal ? size.Width : size.Height;

    private static bool IsSpacer(UIElement child)
        // Tolerance for layout rounding at fractional DPI scales.
        => child is Border { Width: 1, Height: 1, HorizontalAlignment: HorizontalAlignment.Stretch, VerticalAlignment: VerticalAlignment.Stretch, Background: null }
           && child.DesiredSize.Width <= 1.5 && child.DesiredSize.Height <= 1.5;
}
