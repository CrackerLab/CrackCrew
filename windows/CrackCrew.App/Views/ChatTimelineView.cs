using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// ChatTimelineView.swift — the scrolling message list: load-more history, the streaming live bubble,
/// the edge fade mask, and the follow-the-bottom / "回到最新" behaviour. Bubbles are re-driven with
/// <see cref="MessageBubbleView.Update"/> instead of being recreated when only the message changed,
/// so hover and expansion state survive a refresh.
/// </summary>
public sealed class ChatTimelineView : StoreView
{
    private readonly Binding<bool> _followsLatest;
    private readonly Binding<Dictionary<Guid, Guid>> _savedChatAnchors;
    private readonly Binding<Guid?> _visibleChatAnchor;
    private readonly Binding<Dictionary<Guid, int>> _historyLimits;

    private readonly ScrollViewer _scroll;
    private readonly StackPanel _list;
    private readonly Grid _root;
    private readonly FrameworkElement _jumpToLatest;

    private readonly Dictionary<Guid, ContentControl> _hosts = [];
    private Guid? _lastRoomId;
    private int _lastMessageCount = -1;
    private double _lastDetailWidth;

    public ChatTimelineView(OrchestratorStore store, Binding<bool> followsLatest,
        Binding<Dictionary<Guid, Guid>> savedChatAnchors, Binding<Guid?> visibleChatAnchor,
        Binding<Dictionary<Guid, int>> historyLimits) : base(store)
    {
        _followsLatest = followsLatest;
        _savedChatAnchors = savedChatAnchors;
        _visibleChatAnchor = visibleChatAnchor;
        _historyLimits = historyLimits;

        _list = new StackPanel { Margin = new Thickness(22, 16, 22, 16) };
        _scroll = new ScrollViewer
        {
            Content = _list,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto
        };
        _scroll.ScrollChanged += OnScrollChanged;
        _scroll.SizeChanged += (_, _) => ApplyEdgeFadeMask();

        // `.overlay(alignment: .bottomTrailing)` — the jump button of a scrolled-up timeline.
        var jumpContent = ViewKit.Row(6);
        jumpContent.Children.Add(ViewKit.Icon("arrow.down", 12, "TextPrimaryBrush"));
        jumpContent.Children.Add(ViewKit.Caption("回到最新", 12, FontWeights.Medium, "TextPrimaryBrush"));
        var jumpButton = PlainButton.Make(new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(12, 6, 12, 6),
            Child = jumpContent
        }, 999, () =>
        {
            _followsLatest.Value = true;
            ScrollToBottom();
        }, automationName: "回到最新");
        System.Windows.Controls.Panel.SetZIndex(jumpButton, 1);
        jumpButton.Margin = new Thickness(0, 0, 18, 12);
        jumpButton.HorizontalAlignment = HorizontalAlignment.Right;
        jumpButton.VerticalAlignment = VerticalAlignment.Bottom;
        _jumpToLatest = jumpButton;

        _root = new Grid();
        _root.Children.Add(_scroll);
        _root.Children.Add(_jumpToLatest);
        Content = _root;

        // `.onAppear` — land at the newest message once the first layout exists.
        Loaded += (_, _) => Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Loaded,
            () => ScrollToBottom());
    }

    /// `detailWidth`: the bubble canvas width; set by the main window on resize.
    public double DetailWidth { get; set; } = 900;

    /// The timeline rebuilds on room, roster and message changes only — not on every store tick.
    protected override bool RefreshesOn(string? propertyName)
        => propertyName is null || propertyName is "Rooms" or "SelectedRoomId" or "Agents" or "ActiveOrchestratorId";

    protected override void Update()
    {
        var room = Store.CurrentRoom;
        var roomId = room?.Id;

        if (_lastRoomId != roomId)
        {
            // `.onChange(of: store.selectedRoomId)` — save the previous room's anchor, restore the new one.
            if (_lastRoomId is { } previous)
            {
                _savedChatAnchors.Value[previous] = _followsLatest.Value
                    ? Guid.Empty
                    : _visibleChatAnchor.Value ?? Guid.Empty;
            }
            _lastRoomId = roomId;
            _hosts.Clear();
            _list.Children.Clear();

            var anchor = roomId is { } id && _savedChatAnchors.Value.TryGetValue(id, out var saved)
                && saved != Guid.Empty ? saved : (Guid?)null;
            _followsLatest.Value = anchor is null;
            Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Loaded, () =>
            {
                if (anchor is { } target) ScrollToMessage(target, top: true);
                else ScrollToBottom();
            });
        }

        var widthChanged = Math.Abs(DetailWidth - _lastDetailWidth) > 0.5;
        var countChanged = room?.Messages.Count != _lastMessageCount;
        _lastMessageCount = room?.Messages.Count ?? 0;
        _lastDetailWidth = DetailWidth;

        if (roomId is null || room is null)
        {
            _hosts.Clear();
            _list.Children.Clear();
            _jumpToLatest.Visibility = Visibility.Collapsed;
            return;
        }

        RebuildMessages(room, widthChanged);
        _jumpToLatest.Visibility = _followsLatest.Value ? Visibility.Collapsed : Visibility.Visible;

        // `.onChange(of: store.currentRoom?.messages.count)` — follow the newest message while pinned.
        if (countChanged && _followsLatest.Value)
        {
            Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Loaded, () => ScrollToBottom());
        }
    }

    private void RebuildMessages(TaskRoom room, bool widthChanged)
    {
        var limit = _historyLimits.Value.TryGetValue(room.Id, out var savedLimit) ? savedLimit : 160;
        var messages = room.Messages.Count > limit
            ? room.Messages.GetRange(room.Messages.Count - limit, limit)
            : room.Messages;

        var visible = new List<(ContentControl Host, Guid Id, bool IsLive)>();

        _list.Children.Clear();

        if (messages.Count < room.Messages.Count)
        {
            var firstId = messages.Count > 0 ? messages[0].Id : (Guid?)null;
            var loadMore = PlainButton.Make(ViewKit.Caption("加载更早消息", 13, FontWeights.Normal, "TextSecondaryBrush"),
                10, () =>
                {
                    _historyLimits.Value[room.Id] = limit + 160;
                    _historyLimits.Value = _historyLimits.Value;
                    Update();
                    Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Loaded, () =>
                    {
                        if (firstId is { } anchor) ScrollToMessage(anchor, top: true);
                    });
                }, automationName: "加载更早消息");
            loadMore.Margin = new Thickness(0, 0, 0, 16);
            loadMore.HorizontalAlignment = HorizontalAlignment.Center;
            loadMore.Padding = new Thickness(10, 6, 10, 6);
            _list.Children.Add(loadMore);
        }

        foreach (var message in messages)
        {
            var agent = Store.Agents.FirstOrDefault(candidate => candidate.Id == message.AgentId);
            var isOrchestrator = message.AgentId is { } agentId && agentId == Store.ActiveOrchestrator?.Id;
            var live = message.IsStreaming ? Store.LiveMessageFor(message.Id) : null;

            if (!_hosts.TryGetValue(message.Id, out var host))
            {
                host = new ContentControl { Tag = message.Id, Focusable = false };
                _hosts[message.Id] = host;
            }

            var isLive = false;
            switch (live)
            {
                case { } liveMessage:
                    isLive = true;
                    if (host.Content is LiveMessageBubble existing && existing.Live == liveMessage)
                    {
                        if (widthChanged) existing.ReDrive(DetailWidth);
                    }
                    else
                    {
                        host.Content = new LiveMessageBubble(liveMessage, agent, isOrchestrator,
                            DetailWidth, Store.OpenFileCard, OnLiveOutput);
                    }
                    break;
                default:
                    if (host.Content is MessageBubbleView bubble)
                    {
                        bubble.Update(message, agent, isOrchestrator, DetailWidth, null);
                    }
                    else
                    {
                        host.Content = new MessageBubbleView(message, agent, isOrchestrator,
                            DetailWidth, Store.OpenFileCard);
                    }
                    break;
            }

            visible.Add((host, message.Id, isLive));
        }

        // LazyVStack(spacing: 16): the gap sits between items, not after the last one.
        for (var index = 0; index < visible.Count; index++)
        {
            var (host, _, _) = visible[index];
            host.Margin = index < visible.Count - 1 ? new Thickness(0, 0, 0, 16) : new Thickness(0);
            if (_list.Children.Count == 0 || !_list.Children.Contains(host)) _list.Children.Add(host);
        }

        foreach (var stale in _hosts.Where(pair => !visible.Exists(entry => entry.Id == pair.Key)).ToList())
        {
            _hosts.Remove(stale.Key);
        }
    }

    private void OnLiveOutput()
    {
        // `onVisibleOutput` of LiveMessageBubble — keep chasing the bottom while pinned.
        if (_followsLatest.Value) Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Background,
            () => ScrollToBottom());
    }

    // MARK: - Scroll behaviour

    private void OnScrollChanged(object sender, ScrollChangedEventArgs args)
    {
        if (_scroll.ExtentHeight <= 0) return;
        var distanceFromBottom = _scroll.ExtentHeight - _scroll.VerticalOffset - _scroll.ViewportHeight;
        var nearBottom = distanceFromBottom < 100;
        if (nearBottom != _followsLatest.Value)
        {
            // `.onScrollGeometryChange` — `followsLatest` tracks the bottom edge.
            _followsLatest.Value = nearBottom;
        }
        if (!_followsLatest.Value)
        {
            _visibleChatAnchor.Value = ComputeVisibleAnchor();
        }
        _jumpToLatest.Visibility = _followsLatest.Value ? Visibility.Collapsed : Visibility.Visible;
    }

    private Guid? ComputeVisibleAnchor()
    {
        // The message at (or crossing) the top edge of the viewport, in list order.
        foreach (UIElement child in _list.Children)
        {
            if (child is not ContentControl { Tag: Guid id } host || id == Guid.Empty) continue;
            if (!host.IsLoaded && host.ActualHeight <= 0) continue;
            try
            {
                var top = host.TransformToAncestor(_scroll).Transform(new Point(0, 0)).Y;
                var bottom = top + host.ActualHeight;
                if (bottom > 0 && top < _scroll.ActualHeight) return id;
            }
            catch
            {
                // Not yet in the visual tree — the next scroll event will see it.
            }
        }
        return null;
    }

    private void ScrollToBottom() => _scroll.ScrollToEnd();

    private void ScrollToMessage(Guid id, bool top)
    {
        if (!_hosts.TryGetValue(id, out var host)) return;
        try
        {
            _scroll.UpdateLayout();
            var offset = host.TransformToAncestor(_list).Transform(new Point(0, 0)).Y;
            _scroll.ScrollToVerticalOffset(Math.Max(0, top ? offset
                : offset - _scroll.ViewportHeight + host.ActualHeight));
        }
        catch
        {
            // The anchor left the list before the deferred scroll ran.
        }
    }

    /// `timelineEdgeFadeMask` — the content fades out under the floating top and bottom chrome.
    private void ApplyEdgeFadeMask()
    {
        var height = Math.Max(1, _scroll.ActualHeight);
        var topClearEnd = Math.Min(0.25, 44.0 / height);
        var topOpaqueStart = Math.Min(0.35, 66.0 / height);
        var bottomOpaqueEnd = Math.Max(0.65, (height - 76.0) / height);
        var bottomClearStart = Math.Max(0.75, (height - 54.0) / height);

        _scroll.OpacityMask = new LinearGradientBrush
        {
            StartPoint = new Point(0, 0),
            EndPoint = new Point(0, 1),
            GradientStops =
            [
                new GradientStop(Colors.Transparent, 0.0),
                new GradientStop(Colors.Transparent, topClearEnd),
                new GradientStop(Colors.Black, topOpaqueStart),
                new GradientStop(Colors.Black, bottomOpaqueEnd),
                new GradientStop(Colors.Transparent, bottomClearStart),
                new GradientStop(Colors.Transparent, 1.0)
            ]
        };
    }
}
