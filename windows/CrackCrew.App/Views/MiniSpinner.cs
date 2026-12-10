using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;

namespace CrackCrew.App;

/// <summary>
/// SwiftUI `ProgressView().controlSize(.mini).scaleEffect(0.72)` — the small indeterminate spinner of
/// the streaming header and the context-compression pill: a rounded arc sweeping around a circle.
/// </summary>
public sealed class MiniSpinner : FrameworkElement
{
    private readonly System.Windows.Shapes.Path _arc = new()
    {
        StrokeThickness = 1.6,
        StrokeStartLineCap = PenLineCap.Round,
        StrokeEndLineCap = PenLineCap.Round,
        IsHitTestVisible = false
    };
    private readonly RotateTransform _rotation = new();
    private readonly UIElement _visual;

    public MiniSpinner(double size = 10)
    {
        Size = size;
        _arc.RenderTransform = _rotation;
        _arc.RenderTransformOrigin = new Point(0.5, 0.5);
        _visual = _arc;
        AddLogicalChild(_visual);
        AddVisualChild(_visual);
        IsHitTestVisible = false;
        Loaded += (_, _) =>
        {
            _arc.Stroke = ViewKit.Brush("AppleBlueBrush");
            var spin = new DoubleAnimation(0, 360, TimeSpan.FromSeconds(0.9))
            {
                RepeatBehavior = RepeatBehavior.Forever
            };
            _rotation.BeginAnimation(RotateTransform.AngleProperty, spin);
        };
        Unloaded += (_, _) => _rotation.BeginAnimation(RotateTransform.AngleProperty, null);
    }

    public double Size { get; }

    protected override int VisualChildrenCount => 1;

    protected override Visual GetVisualChild(int index) => _visual;

    protected override Size MeasureOverride(Size availableSize) => new(Size, Size);

    protected override Size ArrangeOverride(Size finalSize)
    {
        var radius = Math.Max(1, Size / 2 - _arc.StrokeThickness / 2 - 0.5);
        var center = Size / 2;
        // A 270° sweep: the gap that makes the rotation read as "indeterminate".
        var geometry = new PathGeometry(new[]
        {
            new PathFigure(new Point(center + radius, center),
            [
                new ArcSegment(new Point(center, center - radius), new Size(radius, radius),
                    270, true, SweepDirection.Clockwise, true)
            ], false)
        });
        geometry.Freeze();
        _arc.Data = geometry;
        _visual.Arrange(new Rect(finalSize));
        return new Size(Size, Size);
    }
}
