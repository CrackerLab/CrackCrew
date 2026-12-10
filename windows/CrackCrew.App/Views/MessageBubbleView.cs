using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. MessageBubbleView.swift — one chat message: user bubble or the agent surface with thinking, activities, usage and file cards.
public sealed class MessageBubbleView : UserControl
{
    public MessageBubbleView(ChatMessage message, AgentConfig? agent, bool isOrchestrator, double canvasWidth = 900, Action<FileCardItem>? onOpenFile = null, Action? onVisibleOutput = null, LiveChatMessage? liveState = null) { }

    /// A store view replaces its message instead of recreating the control.
    public void Update(ChatMessage message, AgentConfig? agent, bool isOrchestrator, double canvasWidth,
        LiveChatMessage? liveState) { }
}
