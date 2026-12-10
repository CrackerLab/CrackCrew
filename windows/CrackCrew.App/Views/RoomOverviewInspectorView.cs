using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. RoomOverviewInspectorView.swift — the trailing summary panel of a room.
public sealed class RoomOverviewInspectorView : StoreView
{
    public RoomOverviewInspectorView(OrchestratorStore store, TaskRoom room, Action onClose, Action<Guid> onJumpToRoom, Action onShowCheckpoint) : base(store) { }

    protected override void Update() { }
}
