using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// RoomHeaderAvatars.swift — `IMessageCutoutAvatarStack`: the first four members overlapping in a
/// row, each previous avatar cleanly sliced by a crescent, then a "+N" bubble.
///
/// The Swift stack fixes its metrics (22 pt avatars, 15.5 pt step, 3.2 pt gap) and takes no size; the
/// `size` parameter exists only to satisfy the constructor contract and is not applied. The macOS
/// crescent is a `blendMode(.destinationOut)` hole; WPF has no per-shape blend modes, so the crescent
/// is painted with the canvas background brush (`DetailCanvasBackgroundBrush`) — the same color the
/// group-header cluster uses as its halo — which slices the previous avatar the same way on the
/// surfaces the stack appears on.
/// </summary>
public sealed class IMessageAvatarStack : FrameworkElement
{
    private const double AvatarSize = 22;
    private const double Step = 15.5;
    private const double CutoutGap = 3.2;

    private readonly Grid _visual;
    private readonly double _width;

    public IMessageAvatarStack(IReadOnlyList<AgentConfig> members, ICollection<string> busyIds, double size = 26)
    {
        var shown = members.Take(4).ToList();
        var overflow = Math.Max(0, members.Count - 4);
        var totalSlots = shown.Count + (overflow > 0 ? 1 : 0);
        _width = totalSlots > 0 ? AvatarSize + (totalSlots - 1) * Step : AvatarSize;

        _visual = new Grid { Width = _width, Height = AvatarSize, HorizontalAlignment = HorizontalAlignment.Left };

        void Place(FrameworkElement element, double x, double width, double height)
        {
            element.HorizontalAlignment = HorizontalAlignment.Left;
            element.VerticalAlignment = VerticalAlignment.Center;
            element.Margin = new Thickness(x, 0, 0, 0);
            element.Width = width;
            element.Height = height;
            _visual.Children.Add(element);
        }

        for (var index = 0; index < shown.Count; index++)
        {
            var member = shown[index];
            var offset = index * Step;
            if (index > 0)
            {
                Place(Cutout(), offset - CutoutGap * 0.5, AvatarSize + CutoutGap, AvatarSize + CutoutGap);
            }
            Place(new IMessageAvatarCircle(member, busyIds.Contains(member.Id), isOrchestrator: false,
                ringColor: Colors.Transparent, size: AvatarSize), offset, AvatarSize, AvatarSize);
        }

        if (overflow > 0)
        {
            var offset = shown.Count * Step;
            Place(Cutout(), offset - CutoutGap * 0.5, AvatarSize + CutoutGap, AvatarSize + CutoutGap);

            var bubble = new Grid { Width = AvatarSize, Height = AvatarSize };
            bubble.Children.Add(new System.Windows.Shapes.Ellipse
            {
                Fill = new SolidColorBrush(Color.FromArgb(0x6B, 0x80, 0x80, 0x80)) // Color.gray.opacity(0.42)
            });
            bubble.Children.Add(new TextBlock
            {
                Text = $"+{overflow}",
                FontSize = 9,
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            });
            Typography.SetNumeralAlignment((TextBlock)bubble.Children[1], FontNumeralAlignment.Tabular);
            Place(bubble, offset, AvatarSize, AvatarSize);
        }

        AddLogicalChild(_visual);
        AddVisualChild(_visual);
    }

    private static System.Windows.Shapes.Ellipse Cutout() => new()
    {
        Fill = ViewKit.Brush("DetailCanvasBackgroundBrush")
    };

    protected override int VisualChildrenCount => 1;

    protected override Visual GetVisualChild(int index) => _visual;

    protected override Size MeasureOverride(Size availableSize) => new(_width, AvatarSize);

    protected override Size ArrangeOverride(Size finalSize)
    {
        _visual.Arrange(new Rect(0, (finalSize.Height - AvatarSize) / 2, _width, AvatarSize));
        return new Size(_width, AvatarSize);
    }
}
