using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. MessageComposerView.swift — the input box with @mentions and the permission-mode picker.
public sealed class MessageComposerView : StoreView
{
    public MessageComposerView(OrchestratorStore store, Binding<string> inputText, Binding<int> mentionSelectedIndex, Binding<string?> mentionDismissedAtText, Binding<bool> showPermissionPopover, string activeOrchestratorName) : base(store) { }

    protected override void Update() { }
}
