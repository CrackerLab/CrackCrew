using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. RoomHeaderView.swift — the top chrome: member cluster, title, permission and panel toggles.
public sealed class RoomHeaderView : StoreView
{
    public RoomHeaderView(OrchestratorStore store, Binding<bool> sidebarVisible, Binding<bool> showOrchestratorPicker, Binding<bool> showGroupMembersPopover, Binding<bool> showFreeInvitableMembers, Binding<bool> showUndoCheckpointPopover, Binding<bool> showOverviewInspector, string activeOrchestratorName, Action onAddAgent, Action<AgentConfig> onEditAgent) : base(store) { }

    protected override void Update() { }
}
