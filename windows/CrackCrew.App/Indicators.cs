using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using System.Windows.Threading;

namespace CrackCrew.App;

/// <summary>
/// Calm 6pt Apple semantic dot with a gentle pulse ring when active (`AppleStatusDot`).
/// </summary>
public sealed class AppleStatusDot : FrameworkElement
{
    public static readonly DependencyProperty ColorProperty = DependencyProperty.Register(
        nameof(Color), typeof(Color), typeof(AppleStatusDot), new FrameworkPropertyMetadata(Colors.Gray, FrameworkPropertyMetadataOptions.AffectsRender));

    public static readonly DependencyProperty IsActiveProperty = DependencyProperty.Register(
        nameof(IsActive), typeof(bool), typeof(AppleStatusDot), new FrameworkPropertyMetadata(false, FrameworkPropertyMetadataOptions.AffectsRender, OnActiveChanged));

    public static readonly DependencyProperty SizeProperty = DependencyProperty.Register(
        nameof(Size), typeof(double), typeof(AppleStatusDot), new FrameworkPropertyMetadata(6.0, FrameworkPropertyMetadataOptions.AffectsRender | FrameworkPropertyMetadataOptions.AffectsMeasure));

    private readonly Ellipse _ring = new() { StrokeThickness = 1.1, IsHitTestVisible = false };
    private readonly Ellipse _dot = new() { IsHitTestVisible = false };
    private readonly ScaleTransform _ringScale = new(1, 1);
    private readonly UIElement _visual;

    public AppleStatusDot()
    {
        _ring.RenderTransform = _ringScale;
        _ring.RenderTransformOrigin = new Point(0.5, 0.5);
        var panel = new Grid { IsHitTestVisible = false };
        panel.Children.Add(_ring);
        panel.Children.Add(_dot);
        _visual = panel;
        AddLogicalChild(_visual);
        AddVisualChild(_visual);
        IsHitTestVisible = false;
        Loaded += (_, _) => RestartPulse();
        Unloaded += (_, _) => _ring.BeginAnimation(OpacityProperty, null);
    }

    public Color Color { get => (Color)GetValue(ColorProperty); set => SetValue(ColorProperty, value); }
    public bool IsActive { get => (bool)GetValue(IsActiveProperty); set => SetValue(IsActiveProperty, value); }
    public double Size { get => (double)GetValue(SizeProperty); set => SetValue(SizeProperty, value); }

    protected override int VisualChildrenCount => 1;

    protected override Visual GetVisualChild(int index) => _visual;

    protected override Size MeasureOverride(Size availableSize)
    {
        var size = Size + 6;
        _visual.Measure(new Size(size, size));
        return new Size(size, size);
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        _dot.Fill = new SolidColorBrush(Color);
        _ring.Stroke = new SolidColorBrush(Color) { Opacity = 0.45 };
        _dot.Width = _dot.Height = Size;
        _ring.Width = _ring.Height = Size + 2;
        _visual.Arrange(new Rect(finalSize));
        return finalSize;
    }

    private static void OnActiveChanged(DependencyObject target, DependencyPropertyChangedEventArgs args)
    {
        ((AppleStatusDot)target).RestartPulse();
    }

    private void RestartPulse()
    {
        if (!IsActive || !IsLoaded)
        {
            _ring.BeginAnimation(OpacityProperty, null);
            _ring.Opacity = 0;
            return;
        }
        _ringScale.BeginAnimation(ScaleTransform.ScaleXProperty, null);
        _ringScale.BeginAnimation(ScaleTransform.ScaleYProperty, null);
        _ringScale.ScaleX = _ringScale.ScaleY = 1.0;
        _ring.Opacity = 0.75;
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
        {
            var grow = new DoubleAnimation(1.85, TimeSpan.FromSeconds(1.5)) { EasingFunction = new QuadraticEase() };
            var fade = new DoubleAnimation(0, TimeSpan.FromSeconds(1.5)) { EasingFunction = new QuadraticEase() };
            _ringScale.BeginAnimation(ScaleTransform.ScaleXProperty, grow);
            _ringScale.BeginAnimation(ScaleTransform.ScaleYProperty, grow);
            _ring.BeginAnimation(OpacityProperty, fade);
        });
    }
}

/// <summary>
/// Delicate optical shimmer sweep for the implicit Dynamic Island review pill
/// (`AppleShimmerOverlay`): a narrow highlight drifting across a capsule, every 2.4 s.
/// </summary>
public sealed class AppleShimmerOverlay : FrameworkElement
{
    private readonly LinearGradientBrush _brush = new LinearGradientBrush
    {
        StartPoint = new Point(0, 0.5),
        EndPoint = new Point(1, 0.5)
    };
    private readonly Rectangle _band = new() { IsHitTestVisible = false };
    private readonly TranslateTransform _offset = new();
    private readonly UIElement _visual;

    public AppleShimmerOverlay()
    {
        _band.Fill = _brush;
        _band.RenderTransform = _offset;
        var clip = new Border { CornerRadius = new CornerRadius(12), ClipToBounds = true, IsHitTestVisible = false };
        var panel = new Grid { IsHitTestVisible = false };
        panel.Children.Add(_band);
        clip.Child = panel;
        _visual = clip;
        AddLogicalChild(_visual);
        AddVisualChild(_visual);
        IsHitTestVisible = false;
        Loaded += OnLoaded;
        Unloaded += (_, _) => _offset.BeginAnimation(TranslateTransform.XProperty, null);
    }

    protected override int VisualChildrenCount => 1;

    protected override Visual GetVisualChild(int index) => _visual;

    protected override Size ArrangeOverride(Size finalSize)
    {
        _visual.Arrange(new Rect(finalSize));
        return finalSize;
    }

    private void OnLoaded(object sender, RoutedEventArgs args)
    {
        var width = Math.Max(60, ActualWidth * 0.45);
        _band.Height = ActualHeight;
        _band.Arrange(new Rect(0, 0, width, ActualHeight));
        var highlight = (Brush)FindResource("ShimmerBrush");
        var transparent = new SolidColorBrush(Colors.Transparent);
        _brush.GradientStops = new GradientStopCollection(
        [
            new GradientStop(transparent.Color, 0),
            new GradientStop(((SolidColorBrush)highlight).Color, 0.5),
            new GradientStop(transparent.Color, 1)
        ]);
        var drift = new DoubleAnimation(-0.7 * ActualWidth, 1.4 * ActualWidth, TimeSpan.FromSeconds(2.4))
        {
            RepeatBehavior = RepeatBehavior.Forever
        };
        _offset.BeginAnimation(TranslateTransform.XProperty, drift);
    }
}
