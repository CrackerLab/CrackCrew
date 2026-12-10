using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace CrackCrew.App.Views;

/// <summary>
/// The 52-week GitHub/QuotaView-style activity heatmap of UsageDashboardView.swift's
/// `activityHeatmapCard`. SwiftUI has no WPF counterpart, so the week columns, the month header and
/// the weekday axis are drawn on a Canvas with Shape elements; hover tracking runs off MouseMove and
/// reports the day under the cursor (Swift `.onHover` per cell) with the same enter/leave semantics.
/// </summary>
/// <remarks>Internal: its surface exposes the view's internal heatmap cell records.</remarks>
internal sealed class UsageHeatmapChart : Canvas
{
    public IReadOnlyList<IReadOnlyList<UsageDashboardView.HeatmapDayCell>> Columns { get; init; } = [];
    public IReadOnlyList<UsageDashboardView.HeatmapData.MonthLabel> MonthLabels { get; init; } = [];
    /// Cell fill by level/future (`heatmapCellColor(level:isFuture:)`).
    public Func<UsageDashboardView.HeatmapDayCell, Brush> CellFill { get; init; } = _ => Brushes.Transparent;
    /// Swift `.help("\(dateString)：\(tokens) tokens")`, empty for future cells.
    public Func<UsageDashboardView.HeatmapDayCell, string?>? CellToolTip { get; init; }
    /// Fires when the hovered day changes; null when the cursor leaves the grid (`hoveredHeatmapDay`).
    public Action<UsageDashboardView.HeatmapDayCell?>? HoveredChanged { get; init; }

    private const double AxisWidth = 18;
    private const double AxisGap = 6;
    private const double CellGap = 3.0;
    private const double MonthRowHeight = 13;
    private const double MonthGap = 5;

    private double _cellSize = 14;
    private double _cornerR = 3.4;
    private Size _renderedSize;
    private System.Windows.Shapes.Rectangle? _hoverOutline;
    private UsageDashboardView.HeatmapDayCell? _hovered;

    protected override Size MeasureOverride(Size availableSize)
    {
        base.MeasureOverride(availableSize); // Canvas measures the drawn children
        var width = double.IsInfinity(availableSize.Width) ? NaturalWidth(14) : availableSize.Width;
        Fit(width);
        return new Size(width, MonthRowHeight + MonthGap + GridHeight());
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        // Redrawing inside arrange invalidates measure; redraw only on a real size change, or the
        // layout loop never idles (which would starve `DispatcherPriority.ApplicationIdle`).
        if (!SizesClose(finalSize, _renderedSize))
        {
            _renderedSize = finalSize;
            Fit(finalSize.Width);
            Rebuild();
        }
        base.ArrangeOverride(finalSize); // Canvas positions the children at SetLeft/SetTop
        return finalSize;
    }

    private static bool SizesClose(Size a, Size b)
        => Math.Abs(a.Width - b.Width) < 0.25 && Math.Abs(a.Height - b.Height) < 0.25;

    private double NaturalWidth(double cellSize)
        => AxisWidth + AxisGap + Columns.Count * cellSize + Math.Max(0, Columns.Count - 1) * CellGap;

    /// `cellSize = max(7, min(14, (usableW - (weekCols - 1) * cellGap) / weekCols))`, the Swift
    /// GeometryReader formula; the rest of the geometry derives from it.
    private void Fit(double width)
    {
        var weekCols = Math.Max(1, Columns.Count);
        var usableWidth = Math.Max(200, width - AxisWidth - AxisGap);
        _cellSize = Math.Max(7.0, Math.Min(14.0, (usableWidth - (weekCols - 1) * CellGap) / weekCols));
        _cornerR = Math.Max(2.0, _cellSize * 0.24);
    }

    private double GridHeight() => 7 * _cellSize + 6 * CellGap;

    private double CellsLeft => AxisWidth + AxisGap;
    private double CellsTop => MonthRowHeight + MonthGap;

    private void Rebuild()
    {
        var hovered = _hovered;
        Children.Clear();
        _hoverOutline = null;
        _hovered = null;

        var textTertiary = ViewKit.Brush("TextTertiaryBrush");

        // Month headers aligned above their week columns (`monthLabels` offsets).
        foreach (var label in MonthLabels)
        {
            var text = ViewKit.Caption(label.Title, 9.5, FontWeights.Medium, "TextTertiaryBrush");
            SetLeft(text, CellsLeft + label.Column * (_cellSize + CellGap));
            SetTop(text, 0);
            Children.Add(text);
        }

        // Weekday axis 一 / 三 / 五 / 日.
        for (var row = 0; row < 7; row++)
        {
            var text = row == 0 ? "一" : row == 2 ? "三" : row == 4 ? "五" : row == 6 ? "日" : "";
            if (text.Length == 0) continue;
            var label = ViewKit.Caption(text, 9, FontWeights.Normal, "TextTertiaryBrush");
            label.Width = AxisWidth;
            label.TextAlignment = TextAlignment.Right;
            SetLeft(label, 0);
            SetTop(label, CellsTop + row * (_cellSize + CellGap) + (_cellSize - label.FontSize) / 2 - 1);
            Children.Add(label);
        }

        // 52 week columns × 7 days.
        for (var column = 0; column < Columns.Count; column++)
        {
            var week = Columns[column];
            for (var row = 0; row < week.Count; row++)
            {
                var cell = week[row];
                var square = new System.Windows.Shapes.Rectangle
                {
                    Width = _cellSize, Height = _cellSize,
                    RadiusX = _cornerR, RadiusY = _cornerR,
                    Fill = CellFill(cell),
                    SnapsToDevicePixels = true
                };
                SetLeft(square, CellsLeft + column * (_cellSize + CellGap));
                SetTop(square, CellsTop + row * (_cellSize + CellGap));
                Children.Add(square);
            }
        }

        MouseMove -= OnChartMouseMove;
        MouseMove += OnChartMouseMove;
        MouseLeave -= OnChartMouseLeave;
        MouseLeave += OnChartMouseLeave;

        // A rebuild in the middle of a preview hover keeps the outline in place.
        if (hovered is not null) SetHovered(hovered);
    }

    private void OnChartMouseMove(object sender, MouseEventArgs args) => Track(args.GetPosition(this));

    /// Preview hook (CRACKCREW_PREVIEW=usage*): drives the hover path without a mouse.
    internal void PreviewSetHover(UsageDashboardView.HeatmapDayCell? cell) => SetHovered(cell);

    private void OnChartMouseLeave(object sender, MouseEventArgs args)
    {
        // Leaving a cell fires Swift `onHover(false)` for it and clears the hover when it matched.
        SetHovered(null);
        ToolTip = null;
    }

    private void Track(Point position)
    {
        UsageDashboardView.HeatmapDayCell? cell = null;
        var column = (int)Math.Floor((position.X - CellsLeft) / (_cellSize + CellGap));
        var row = (int)Math.Floor((position.Y - CellsTop) / (_cellSize + CellGap));
        if (column >= 0 && column < Columns.Count
            && row >= 0 && row < Columns[column].Count
            && position.X >= CellsLeft && position.Y >= CellsTop)
        {
            // Gaps between the squares are outside every cell (`onHover` never fires there).
            var insideX = position.X - CellsLeft - column * (_cellSize + CellGap);
            var insideY = position.Y - CellsTop - row * (_cellSize + CellGap);
            if (insideX <= _cellSize && insideY <= _cellSize) cell = Columns[column][row];
        }

        // A future cell never takes the hover (`if inside && !cell.isFuture`).
        SetHovered(cell is { IsFuture: false } ? cell : null);
        ToolTip = _hovered is not null && CellToolTip is not null ? CellToolTip(_hovered) : null;
    }

    private void SetHovered(UsageDashboardView.HeatmapDayCell? cell)
    {
        if (ReferenceEquals(_hovered, cell)) return;
        _hovered = cell;
        if (_hovered is null)
        {
            if (_hoverOutline is not null) _hoverOutline.Visibility = Visibility.Collapsed;
        }
        else
        {
            _hoverOutline ??= new System.Windows.Shapes.Rectangle
            {
                StrokeThickness = 1.0,
                Fill = Brushes.Transparent,
                IsHitTestVisible = false,
                SnapsToDevicePixels = true
            };
            var stroke = ViewKit.Brush("TextPrimaryBrush");
            if (stroke is SolidColorBrush solid)
            {
                var outline = solid.Clone();
                outline.Opacity = 0.65; // GlassTheme.textPrimary.opacity(0.65)
                _hoverOutline.Stroke = outline;
            }
            _hoverOutline.RadiusX = _cornerR;
            _hoverOutline.RadiusY = _cornerR;
            _hoverOutline.Width = _cellSize;
            _hoverOutline.Height = _cellSize;
            var index = IndexOf(_hovered);
            if (index is { } found)
            {
                SetLeft(_hoverOutline, CellsLeft + found.Column * (_cellSize + CellGap) - 0.5);
                SetTop(_hoverOutline, CellsTop + found.Row * (_cellSize + CellGap) - 0.5);
                if (!Children.Contains(_hoverOutline)) Children.Add(_hoverOutline);
                _hoverOutline.Visibility = Visibility.Visible;
            }
        }
        HoveredChanged?.Invoke(_hovered);
    }

    private (int Column, int Row)? IndexOf(UsageDashboardView.HeatmapDayCell cell)
    {
        for (var column = 0; column < Columns.Count; column++)
        {
            var week = Columns[column];
            for (var row = 0; row < week.Count; row++)
            {
                if (ReferenceEquals(week[row], cell) || week[row].Id == cell.Id) return (column, row);
            }
        }
        return null;
    }
}
