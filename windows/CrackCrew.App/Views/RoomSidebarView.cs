using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. RoomSidebarView.swift — the translucent list of task rooms.
public sealed class RoomSidebarView : StoreView
{
    public RoomSidebarView(OrchestratorStore store, Binding<bool> showGalaxyView, Binding<bool> showUsageView, Binding<bool> showNewTaskCrewPopover, Binding<HashSet<string>> customNewTaskIds, Binding<bool> showFreeNewTaskMembers, Action onOpenSettings) : base(store) { }

    protected override void Update() { }
}
