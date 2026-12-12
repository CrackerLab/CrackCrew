using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// RoomHeaderAvatars.swift — `IMessageGroupHeaderCluster`: the big orchestrator avatar with the
/// satellite members around it. With at most two satellites the classic symmetric layout puts the
/// hero on top; from three satellites on, the satellites cradle the hero along a 3-slot arc ending
/// at 6:30 (+5° / +55° / +105°), all on top of the big bubble, with a "+N" bubble for the rest.
/// </summary>
public sealed class IMessageGroupHeaderCluster : FrameworkElement
{
    private const double MainSize = 38;

    private readonly AgentConfig? _orchestrator;
    private readonly string _orchestratorName;
    private readonly bool _orchestratorBusy;
    private readonly IReadOnlyList<AgentConfig> _satellites;
    private readonly ICollection<string> _busyIds;
    private readonly Action _onTapOrchestrator;
    private readonly Action _onTapMembers;

    private readonly Grid _visual;
    private readonly double _frameWidth;
    private readonly double _frameHeight;

    public IMessageGroupHeaderCluster(AgentConfig? orchestrator, string orchestratorName, bool orchestratorBusy,
        IReadOnlyList<AgentConfig> satellites, ICollection<string> busyIds, Action onTapOrchestrator, Action onTapMembers)
    {
        _orchestrator = orchestrator;
        _orchestratorName = orchestratorName;
        _orchestratorBusy = orchestratorBusy;
        _satellites = satellites;
        _busyIds = busyIds;
        _onTapOrchestrator = onTapOrchestrator;
        _onTapMembers = onTapMembers;

        var satCount = satellites.Count;
        var dark = ViewKit.IsDark;

        if (satCount <= 2)
        {
            // <= 3 total members: classic symmetrical layout with the big orchestrator bubble ON TOP.
            var satSize = 18.0;
            var mainYOffset = satCount > 0 ? -2 : 0;
            _frameWidth = satCount > 0 ? 74 : 44;
            _frameHeight = 44;
            var centerX = _frameWidth / 2;
            var centerY = _frameHeight / 2;

            _visual = new Grid { Width = _frameWidth, Height = _frameHeight };

            if (satCount == 1)
            {
                _visual.Children.Add(SatelliteAvatarButton(satellites[0], satSize, dark,
                    centerX + 22, centerY + 9));
            }
            else if (satCount == 2)
            {
                _visual.Children.Add(SatelliteAvatarButton(satellites[0], satSize, dark,
                    centerX - 22, centerY + 9));
                _visual.Children.Add(SatelliteAvatarButton(satellites[1], satSize, dark,
                    centerX + 22, centerY + 9));
            }

            _visual.Children.Add(HeroOrchestratorButton(dark, centerX, centerY + mainYOffset));
        }
        else
        {
            // >= 4 total members: 3-slot cradling arc ending at 6:30 (+5° / +55° / +105°).
            var satSize = 17.5;
            const double orbitRadius = 22.5;
            double[] angles = [5, 55, 105];
            var maxDirect = satCount > 3 ? 2 : 3;
            var visibleSats = satellites.Take(maxDirect).ToList();
            var overflowCount = Math.Max(0, satCount - maxDirect);

            var rawSatPoints = angles.Select(deg =>
            {
                var rad = deg * Math.PI / 180.0;
                return new Point(Math.Cos(rad) * orbitRadius, Math.Sin(rad) * orbitRadius);
            }).ToList();

            var mainR = MainSize / 2 + 2;
            var satR = satSize / 2 + 1.6;
            var (minX, maxX, minY, maxY) = ComputeBounds(mainR, satR, rawSatPoints);
            var shiftX = -(minX + maxX) / 2;
            var shiftY = -(minY + maxY) / 2;
            _frameWidth = Math.Max(44, Math.Ceiling(maxX - minX) + 4);
            _frameHeight = Math.Max(44, Math.Ceiling(maxY - minY) + 4);
            var centerX = _frameWidth / 2;
            var centerY = _frameHeight / 2;

            _visual = new Grid { Width = _frameWidth, Height = _frameHeight };

            // 1. Hero big bubble underneath.
            _visual.Children.Add(HeroOrchestratorButton(dark, centerX + shiftX, centerY + shiftY));

            // 2. All 3 small bubbles layered ON TOP of the big bubble.
            for (var index = 0; index < visibleSats.Count; index++)
            {
                var point = rawSatPoints[index];
                _visual.Children.Add(SatelliteAvatarButton(visibleSats[index], satSize, dark,
                    centerX + point.X + shiftX, centerY + point.Y + shiftY));
            }

            if (overflowCount > 0)
            {
                var point = rawSatPoints[^1];
                _visual.Children.Add(OverflowButton(overflowCount, satSize, dark,
                    centerX + point.X + shiftX, centerY + point.Y + shiftY));
            }
        }

        AddLogicalChild(_visual);
        AddVisualChild(_visual);
    }

    private static (double MinX, double MaxX, double MinY, double MaxY) ComputeBounds(
        double mainR, double satR, List<Point> points)
    {
        var minX = -mainR;
        var maxX = mainR;
        var minY = -mainR;
        var maxY = mainR;
        foreach (var point in points)
        {
            minX = Math.Min(minX, point.X - satR);
            maxX = Math.Max(maxX, point.X + satR);
            minY = Math.Min(minY, point.Y - satR);
            maxY = Math.Max(maxY, point.Y + satR);
        }
        return (minX, maxX, minY, maxY);
    }

    private FrameworkElement HeroOrchestratorButton(bool dark, double centerX, double centerY)
    {
        var halo = ViewKit.Brush("DetailCanvasBackgroundBrush");
        var avatar = new Grid { Width = MainSize + 4, Height = MainSize + 4 };
        avatar.Children.Add(new System.Windows.Shapes.Ellipse { Fill = halo });
        avatar.Children.Add(new Border
        {
            Width = MainSize + 4,
            Height = MainSize + 4,
            CornerRadius = new CornerRadius((MainSize + 4) / 2),
            Child = new ModelBrandAvatarView(_orchestrator, _orchestratorName, MainSize)
        });
        avatar.Children.Add(new System.Windows.Shapes.Ellipse
        {
            Width = MainSize + 4,
            Height = MainSize + 4,
            Stroke = _orchestratorBusy
                ? new SolidColorBrush(WithAlpha(ViewKit.Color("AppleBlueBrush"), 0.65))
                : ViewKit.Brush("HairlineBrush"),
            StrokeThickness = _orchestratorBusy ? 1.5 : 0.7
        });

        var button = PlainButton.Make(avatar, (MainSize + 4) / 2, _onTapOrchestrator,
            automationName: "总控",
            toolTip: $"总控：{_orchestratorName}（点击切换总控）");
        button.Effect = new System.Windows.Media.Effects.DropShadowEffect
        {
            BlurRadius = 6,
            ShadowDepth = 2,
            Direction = 270,
            Opacity = dark ? 0.38 : 0.13,
            Color = Colors.Black
        };
        return Place(button, centerX, centerY, MainSize + 4, MainSize + 4);
    }

    private FrameworkElement SatelliteAvatarButton(AgentConfig member, double size, bool dark, double centerX, double centerY)
    {
        var halo = ViewKit.Brush("DetailCanvasBackgroundBrush");
        var outer = size + 3;
        var avatar = new Grid { Width = outer, Height = outer };
        avatar.Children.Add(new System.Windows.Shapes.Ellipse { Fill = halo });
        avatar.Children.Add(new Border
        {
            Width = outer,
            Height = outer,
            CornerRadius = new CornerRadius(outer / 2),
            Child = new ModelBrandAvatarView(member, member.Name, size) { IsBusy = _busyIds.Contains(member.Id) }
        });

        var button = PlainButton.Make(avatar, outer / 2, _onTapMembers,
            automationName: member.Name,
            toolTip: $"{member.Name}（点击管理群成员）");
        button.Effect = new System.Windows.Media.Effects.DropShadowEffect
        {
            BlurRadius = 3.5,
            ShadowDepth = 1.5,
            Direction = 270,
            Opacity = dark ? 0.36 : 0.12,
            Color = Colors.Black
        };
        return Place(button, centerX, centerY, outer, outer);
    }

    private FrameworkElement OverflowButton(int overflowCount, double size, bool dark, double centerX, double centerY)
    {
        var halo = ViewKit.Brush("DetailCanvasBackgroundBrush");
        var outer = size + 3;
        var avatar = new Grid { Width = outer, Height = outer };
        avatar.Children.Add(new System.Windows.Shapes.Ellipse { Fill = halo });
        var bubble = new Grid
        {
            Width = size,
            Height = size,
            Margin = new Thickness(1.5)
        };
        bubble.Children.Add(new System.Windows.Shapes.Ellipse
        {
            Fill = ViewKit.Brush("IncomingBubbleFillBrush")
        });
        bubble.Children.Add(new System.Windows.Shapes.Ellipse
        {
            Stroke = ViewKit.Brush("HairlineBrush"),
            StrokeThickness = 0.6
        });
        bubble.Children.Add(new TextBlock
        {
            Text = $"+{overflowCount}",
            FontSize = 8,
            FontWeight = FontWeights.Bold,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        });
        Typography.SetNumeralAlignment((TextBlock)bubble.Children[2], FontNumeralAlignment.Tabular);
        avatar.Children.Add(bubble);

        var button = PlainButton.Make(avatar, outer / 2, _onTapMembers,
            automationName: "更多群成员",
            toolTip: $"还有 {overflowCount} 位群成员（点击管理）");
        button.Effect = new System.Windows.Media.Effects.DropShadowEffect
        {
            BlurRadius = 3.5,
            ShadowDepth = 1.5,
            Direction = 270,
            Opacity = dark ? 0.34 : 0.12,
            Color = Colors.Black
        };
        return Place(button, centerX, centerY, outer, outer);
    }

    private static FrameworkElement Place(FrameworkElement element, double centerX, double centerY, double width, double height)
    {
        element.HorizontalAlignment = HorizontalAlignment.Left;
        element.VerticalAlignment = VerticalAlignment.Top;
        element.Margin = new Thickness(centerX - width / 2, centerY - height / 2, 0, 0);
        return element;
    }

    private static Color WithAlpha(Color color, double opacity) => Color.FromArgb(
        (byte)Math.Round(color.A * opacity), color.R, color.G, color.B);

    protected override int VisualChildrenCount => 1;

    protected override Visual GetVisualChild(int index) => _visual;

    protected override Size MeasureOverride(Size availableSize) => new(_frameWidth, _frameHeight);

    protected override Size ArrangeOverride(Size finalSize)
    {
        _visual.Arrange(new Rect((finalSize.Width - _frameWidth) / 2, (finalSize.Height - _frameHeight) / 2,
            _frameWidth, _frameHeight));
        return new Size(_frameWidth, _frameHeight);
    }
}
