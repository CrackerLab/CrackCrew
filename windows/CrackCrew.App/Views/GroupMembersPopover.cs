using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. GroupMembersPopover.swift — the room members list with add/edit and the free pool.
public sealed class GroupMembersPopover : StoreView
{
    public GroupMembersPopover(OrchestratorStore store, Binding<bool> showFreeInvitableMembers, Action onAddAgent, Action<AgentConfig> onEditAgent) : base(store) { }

    protected override void Update() { }
}
