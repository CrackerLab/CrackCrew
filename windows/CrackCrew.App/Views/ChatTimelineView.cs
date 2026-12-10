using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. ChatTimelineView.swift — the scrolling message list with load-more history.
public sealed class ChatTimelineView : StoreView
{
    public ChatTimelineView(OrchestratorStore store, Binding<bool> followsLatest, Binding<Dictionary<Guid, Guid>> savedChatAnchors, Binding<Guid?> visibleChatAnchor, Binding<Dictionary<Guid, int>> historyLimits) : base(store) { }

    /// `detailWidth`: the bubble canvas width; set by the main window on resize.
    public double DetailWidth { get; set; } = 900;
    protected override void Update() { }
}
