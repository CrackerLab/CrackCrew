using System.Windows;
using System.Windows.Controls;

namespace CrackCrew.App;

/// <summary>
/// SwiftUI bubble sizing: the surface hugs its content's ideal (unwrapped) width, capped by the
/// bubble's `maxWidth` and the available canvas width. WPF wrapping TextBlocks instead fill whatever
/// constraint they get, and a `Spacer()` inside reports the full available width, so a plain Border
/// in a star column always stretches. This border measures unconstrained once to learn the ideal
/// width, then re-measures at `min(ideal, MaxWidth, available)` so the surface hugs like the macOS
/// build and long text still wraps.
/// </summary>
public sealed class HugWidthBorder : Border
{
    protected override Size MeasureOverride(Size availableSize)
    {
        var availableWidth = double.IsInfinity(availableSize.Width) ? double.PositiveInfinity : availableSize.Width;

        // 1. The ideal (unwrapped) width of the content. (DesiredSize is stale inside a measure
        //    pass — it is written only after MeasureOverride returns — so the return value is used.)
        var unconstrained = base.MeasureOverride(new Size(double.PositiveInfinity, availableSize.Height));
        var ideal = unconstrained.Width;

        var capped = Math.Min(ideal, MaxWidth);
        var target = double.IsInfinity(availableWidth) ? capped : Math.Min(capped, availableWidth);
        if (double.IsNaN(target) || target <= 0) target = capped;

        // 2. Lay the content out at the chosen width; wrapping text forms its lines inside it.
        var constrained = base.MeasureOverride(new Size(target, availableSize.Height));

        // Hug the measured width unless a cap (maxWidth or the canvas) truncated the ideal.
        var width = ideal > target + 0.5 ? target : constrained.Width;
        return new Size(width, constrained.Height);
    }
}
