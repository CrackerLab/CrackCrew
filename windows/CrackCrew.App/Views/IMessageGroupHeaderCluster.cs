using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// PLACEHOLDER — not ported yet. RoomHeaderAvatars.swift — the orchestrator avatar in front of the satellite members.
public sealed class IMessageGroupHeaderCluster : FrameworkElement
{
    public IMessageGroupHeaderCluster(AgentConfig? orchestrator, string orchestratorName, bool orchestratorBusy, IReadOnlyList<AgentConfig> satellites, ICollection<string> busyIds, Action onTapOrchestrator, Action onTapMembers) { }

}
