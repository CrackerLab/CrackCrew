using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. RoomTodoOverlay.swift — the floating task card at the top trailing corner.
public sealed class FloatingTodoOverlayView : StoreView
{
    public FloatingTodoOverlayView(Guid roomId, IReadOnlyList<TaskTodoItem> todos, OrchestratorStore store, Binding<bool> isExpanded) : base(store) { }

    protected override void Update() { }
}
