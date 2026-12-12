using System.Windows;
using System.Windows.Media;

namespace CrackCrew.App;

/// <summary>
/// Minimalist Apple-style line-art winking Cracker sketch (echoing the CrackCrew mascot) for
/// "开始新任务" — `AppleTriadEmblem`, drawn with the same geometry as the Swift `Canvas`.
/// </summary>
public sealed class AppleTriadEmblem : FrameworkElement
{
    public AppleTriadEmblem()
    {
        Width = 72;
        Height = 64;
        IsHitTestVisible = false;
    }

    protected override void OnRender(DrawingContext context)
    {
        var stroke = (SolidColorBrush)FindResource("EmblemStrokeBrush");
        var fill = (SolidColorBrush)FindResource("EmblemFillBrush");

        var width = ActualWidth;
        var height = ActualHeight;
        var cx = width * 0.5;
        var cy = height * 0.52;
        var half = Math.Min(width, height) * 0.34;

        // Slightly tilted playful scalloped Cracker outline (no stick arms — pure minimal graphic!)
        var biscuit = new StreamGeometry();
        using (var geometry = biscuit.Open())
        {
            const int steps = 180;
            var started = false;
            for (var i = 0; i <= steps; i++)
            {
                var theta = i / (double)steps * Math.PI * 2.0;
                const double n = 3.8;
                var denominator = Math.Pow(Math.Pow(Math.Abs(Math.Cos(theta)), n) + Math.Pow(Math.Abs(Math.Sin(theta)), n), 1.0 / n);
                var baseRadius = half / Math.Max(denominator, 0.001);
                var wave = Math.Cos(theta * 16.0);
                var damp = 0.60 + 0.40 * Math.Abs(Math.Cos(2.0 * theta));
                var radius = baseRadius + 2.2 * wave * damp;
                var point = new Point(cx + Math.Cos(theta) * radius, cy + Math.Sin(theta) * radius);
                if (!started)
                {
                    geometry.BeginFigure(point, false, false);
                    started = true;
                }
                else
                {
                    geometry.LineTo(point, true, false);
                }
            }
        }
        biscuit.Freeze();

        context.DrawGeometry(fill, null, biscuit);
        context.DrawGeometry(null, new Pen(stroke, 1.6) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round, LineJoin = PenLineJoin.Round }, biscuit);

        // 4 tiny subtle symmetric cracker corner dimples
        var dimpleOffset = half * 0.56;
        foreach (var point in new[]
                 {
                     new Point(cx - dimpleOffset, cy - dimpleOffset),
                     new Point(cx + dimpleOffset, cy - dimpleOffset),
                     new Point(cx - dimpleOffset, cy + dimpleOffset),
                     new Point(cx + dimpleOffset, cy + dimpleOffset)
                 })
        {
            context.DrawEllipse(new SolidColorBrush(stroke.Color) { Opacity = 0.55 }, null, point, 1.1, 1.1);
        }

        // Forward-facing minimalist eyes matching the CrackCrew icon: left vertical pill + right "<" wink!
        var eyeY = cy - 1.0;
        const double eyeWidth = 3.4;
        const double eyeHeight = 10.2;
        context.DrawRoundedRectangle(stroke, null,
            new Rect(cx - 9.8, eyeY - eyeHeight * 0.5, eyeWidth, eyeHeight), eyeWidth * 0.5, eyeWidth * 0.5);

        var winkX = cx + 7.6;
        var wink = new StreamGeometry();
        using (var geometry = wink.Open())
        {
            geometry.BeginFigure(new Point(winkX + 2.8, eyeY - 3.6), false, false);
            geometry.LineTo(new Point(winkX - 2.6, eyeY), true, false);
            geometry.LineTo(new Point(winkX + 2.8, eyeY + 3.6), true, false);
        }
        wink.Freeze();
        context.DrawGeometry(null, new Pen(stroke, 2.7) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round, LineJoin = PenLineJoin.Round }, wink);

        // Tiny 4-point AI sparkle floating at top-left (echoing the icon!)
        var sx = cx - half - 5.0;
        var sy = cy - half + 1.0;
        const double sparkleRadius = 4.2;
        var sparkle = new StreamGeometry();
        using (var geometry = sparkle.Open())
        {
            geometry.BeginFigure(new Point(sx, sy - sparkleRadius), true, true);
            geometry.QuadraticBezierTo(new Point(sx + 1.0, sy - 1.0), new Point(sx + sparkleRadius, sy), true, false);
            geometry.QuadraticBezierTo(new Point(sx + 1.0, sy + 1.0), new Point(sx, sy + sparkleRadius), true, false);
            geometry.QuadraticBezierTo(new Point(sx - 1.0, sy + 1.0), new Point(sx - sparkleRadius, sy), true, false);
            geometry.QuadraticBezierTo(new Point(sx - 1.0, sy - 1.0), new Point(sx, sy - sparkleRadius), true, false);
        }
        sparkle.Freeze();
        context.DrawGeometry(new SolidColorBrush(stroke.Color) { Opacity = 0.8 }, null, sparkle);
    }
}
