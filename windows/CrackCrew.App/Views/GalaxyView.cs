using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. GalaxyView.swift — the memory star map with search, filters and zoom.
public sealed class GalaxyView : StoreView
{
    public GalaxyView(OrchestratorStore store, Action onClose, Action<Guid> onJumpToRoom) : base(store) { }

    protected override void Update() { }
}
