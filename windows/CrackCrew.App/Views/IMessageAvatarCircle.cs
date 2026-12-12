using System.Windows;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// RoomHeaderAvatars.swift — `IMessageAvatarCircle`, the authentic macOS iMessage style avatar
/// circle. The Swift body forwards everything to <see cref="ModelBrandAvatarView"/>; `isOrchestrator`
/// and `ringColor` stay in the signature for the callers but are unused there, exactly as in Swift.
/// </summary>
public sealed class IMessageAvatarCircle : FrameworkElement
{
    private readonly ModelBrandAvatarView _avatar;
    private readonly double _size;

    public IMessageAvatarCircle(AgentConfig agent, bool isBusy, bool isOrchestrator, Color ringColor, double size = 28)
    {
        _size = size;
        _avatar = new ModelBrandAvatarView(agent, agent.Name, size) { IsBusy = isBusy };
        AddLogicalChild(_avatar);
        AddVisualChild(_avatar);
    }

    protected override int VisualChildrenCount => 1;

    protected override Visual GetVisualChild(int index) => _avatar;

    protected override Size MeasureOverride(Size availableSize) => new(_size, _size);

    protected override Size ArrangeOverride(Size finalSize)
    {
        _avatar.Arrange(new Rect(0, 0, _size, _size));
        return new Size(_size, _size);
    }
}
