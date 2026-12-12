using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace CrackCrew.App.Views;

/// <summary>
/// Swift Charts `BarMark` stack of UsageDashboardView.swift's `trendChartCard` — vertical stacked
/// bars per time slot (缓存命中 / 常规输入 / 输出与思考), a leading Y axis with dashed grid lines
/// and compact-token labels, and a strided X axis. The Charts framework has no WPF counterpart, so
/// the chart is drawn on a Canvas with Shape elements to keep the project dependency-free.
/// </summary>
public sealed class UsageTrendChart : Canvas
{
    public sealed record Slot(string Label, int CachedTokens, int UncachedTokens, int OutputTokens);

    public IReadOnlyList<Slot> Slots { get; init; } = [];
    public double BarWidth { get; init; } = 12;
    public int AxisStride { get; init; } = 1;
    /// X labels get the ":00" suffix on the 今日 range (Swift `Text("\(s):00")`).
    public bool HourLabels { get; init; }

    private const double ChartHeight = 178;
    private const double TopInset = 4;
    private const double BottomAxisHeight = 18;

    private Size _renderedSize;

    protected override Size MeasureOverride(Size availableSize)
    {
        base.MeasureOverride(availableSize); // Canvas measures the drawn children
        var width = double.IsInfinity(availableSize.Width) ? 320 : availableSize.Width;
        return new Size(width, ChartHeight);
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        // Redrawing inside arrange invalidates measure; redraw only on a real size change, or the
        // layout loop never idles (which would starve `DispatcherPriority.ApplicationIdle`).
        if (Math.Abs(finalSize.Width - _renderedSize.Width) >= 0.25
            || Math.Abs(finalSize.Height - _renderedSize.Height) >= 0.25)
        {
            _renderedSize = finalSize;
            Rebuild(finalSize);
        }
        base.ArrangeOverride(finalSize); // Canvas positions the children at SetLeft/SetTop
        return finalSize;
    }

    private void Rebuild(Size size)
    {
        Children.Clear();
        if (Slots.Count == 0 || size.Width <= 0) return;

        var hairline = ViewKit.Brush("HairlineBrush");
        var textTertiary = ViewKit.Brush("TextTertiaryBrush");
        var textSecondary = ViewKit.Brush("TextSecondaryBrush");
        var green = ViewKit.Brush("AppleGreenBrush");
        var blue = ViewKit.Brush("AppleBlueBrush");
        var purple = Solid(0.66, 0.40, 0.96); // Swift Color(red: 0.66, green: 0.40, blue: 0.96)

        // Y scale: a "nice" maximum with up to four steps, like the Charts `AxisMarks` default.
        var maxTotal = 0;
        foreach (var slot in Slots)
        {
            maxTotal = Math.Max(maxTotal, slot.CachedTokens + slot.UncachedTokens + slot.OutputTokens);
        }
        maxTotal = Math.Max(1, maxTotal);
        var step = NiceStep(maxTotal);
        var niceMax = step * (long)Math.Ceiling(maxTotal / (double)step);

        var axisWidth = 10.0;
        for (var value = 0L; value <= niceMax; value += step)
        {
            axisWidth = Math.Max(axisWidth,
                LabelWidth(UsageDashboardView.FormatCompactTokens((int)value), 10) + 12);
        }

        var plotLeft = axisWidth;
        var plotRight = Math.Max(plotLeft + 10, size.Width - 4);
        var plotTop = TopInset;
        var plotBottom = Math.Max(plotTop + 10, size.Height - BottomAxisHeight);
        var plotHeight = plotBottom - plotTop;
        var plotWidth = plotRight - plotLeft;
        var slotWidth = plotWidth / Slots.Count;

        for (var value = 0L; value <= niceMax; value += step)
        {
            var y = plotBottom - plotHeight * value / niceMax;
            Children.Add(new System.Windows.Shapes.Line
            {
                X1 = plotLeft, X2 = plotRight, Y1 = y, Y2 = y,
                Stroke = hairline, StrokeThickness = 0.5,
                StrokeDashArray = [3.0, 3.0],
                SnapsToDevicePixels = true
            });
            var label = ViewKit.Caption(UsageDashboardView.FormatCompactTokens((int)value), 10,
                FontWeights.Normal, "TextTertiaryBrush", monospacedDigits: true);
            label.Width = axisWidth;
            label.TextAlignment = TextAlignment.Right;
            SetLeft(label, 0);
            SetTop(label, y - label.FontSize / 2 - 2);
            Children.Add(label);
        }

        // Bars: three stacked segments per slot, first series (缓存命中) at the bottom, each with
        // the Swift `cornerRadius(3)`; the fixed `data.barWidth` keeps single slots crisp.
        var width = Math.Min(BarWidth, slotWidth);
        for (var index = 0; index < Slots.Count; index++)
        {
            var slot = Slots[index];
            var x = plotLeft + (index + 0.5) * slotWidth - width / 2;
            var offset = 0.0;
            foreach (var (tokens, fill) in new[]
                     {
                         (slot.CachedTokens, green),
                         (slot.UncachedTokens, blue),
                         (slot.OutputTokens, purple)
                     })
            {
                if (tokens <= 0) continue;
                var height = plotHeight * tokens / niceMax;
                var bar = new System.Windows.Shapes.Rectangle
                {
                    Width = width, Height = height,
                    RadiusX = 3, RadiusY = 3,
                    Fill = fill,
                    SnapsToDevicePixels = true
                };
                SetLeft(bar, x);
                SetTop(bar, plotBottom - offset - height);
                Children.Add(bar);
                offset += height;
            }
        }

        // X labels: `strideAxisValues(from:step:)`, today's hourly slots render as "HH:00".
        foreach (var index in StridedAxisIndices())
        {
            var text = HourLabels ? Slots[index].Label + ":00" : Slots[index].Label;
            var label = ViewKit.Caption(text, 9.5, FontWeights.Normal, "TextSecondaryBrush",
                monospacedDigits: true);
            label.Width = slotWidth;
            label.TextAlignment = TextAlignment.Center;
            SetLeft(label, plotLeft + index * slotWidth);
            SetTop(label, plotBottom + 4);
            Children.Add(label);
        }
    }

    /// Swift `strideAxisValues(from slots:step:)` as slot indices.
    private List<int> StridedAxisIndices()
    {
        var indices = new List<int>();
        if (AxisStride <= 1)
        {
            for (var index = 0; index < Slots.Count; index++) indices.Add(index);
            return indices;
        }
        for (var index = 0; index < Slots.Count; index += AxisStride) indices.Add(index);
        var last = Slots.Count - 1;
        if (indices.Count > 0 && indices[^1] != last
            && last - indices[^1] >= AxisStride / 2)
        {
            indices.Add(last);
        }
        return indices;
    }

    private static long NiceStep(int max)
    {
        var unit = (long)Math.Pow(10, Math.Floor(Math.Log10(max)));
        foreach (var multiplier in new[] { 1, 2, 2.5, 5 })
        {
            var candidate = (long)Math.Round(multiplier * unit);
            if (candidate > 0 && max <= candidate * 4) return candidate;
        }
        return unit * 10;
    }

    private static double LabelWidth(string text, double size)
    {
        var family = ViewKit.Resource<FontFamily>("AppFontFamily");
        var typeface = new Typeface(family, FontStyles.Normal, FontWeights.Normal, FontStretches.Normal);
        var formatted = new FormattedText(text, CultureInfo.InvariantCulture, FlowDirection.LeftToRight,
            typeface, size, ViewKit.Brush("TextTertiaryBrush"), 1.0);
        return formatted.Width;
    }

    private static SolidColorBrush Solid(double red, double green, double blue)
        => new(Color.FromRgb((byte)Math.Round(red * 255), (byte)Math.Round(green * 255), (byte)Math.Round(blue * 255)));
}
