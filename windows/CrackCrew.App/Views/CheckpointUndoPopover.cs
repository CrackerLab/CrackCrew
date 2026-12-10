using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. CheckpointUndoPopover.swift — the preview of the last checkpoint round.
public sealed class CheckpointUndoPopover : StoreView
{
    public CheckpointUndoPopover(OrchestratorStore store, Binding<bool> isPresented) : base(store) { }

    protected override void Update() { }
}
