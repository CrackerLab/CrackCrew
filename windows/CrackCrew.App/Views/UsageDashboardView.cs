using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. UsageDashboardView.swift — usage by model, cost estimates and the cache hit rate.
public sealed class UsageDashboardView : StoreView
{
    public UsageDashboardView(OrchestratorStore store, Action onClose, Action<Guid> onJumpToRoom) : base(store) { }

    protected override void Update() { }
}
