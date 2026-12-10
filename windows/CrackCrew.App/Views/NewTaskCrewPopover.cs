using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. NewTaskCrewPopover.swift — picking the crew of a new task.
public sealed class NewTaskCrewPopover : StoreView
{
    public NewTaskCrewPopover(OrchestratorStore store, Binding<HashSet<string>> customNewTaskIds, Binding<bool> showFreeNewTaskMembers, Action<IReadOnlyList<string>> onCreate) : base(store) { }

    protected override void Update() { }
}
