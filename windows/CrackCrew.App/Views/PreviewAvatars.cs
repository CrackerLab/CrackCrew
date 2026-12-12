using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// CRACKCREW_PREVIEW=avatars — the RoomHeaderAvatars family: the group header cluster with 0/1/2 and
/// 4+ satellites, the cutout avatar stack, and the brand avatar fallbacks.
public static class PreviewAvatars
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name != "avatars") return false;
        var window = new Window
        {
            Title = "CrackCrew — RoomHeaderAvatars",
            Width = 900,
            Height = 300,
            WindowStyle = WindowStyle.None,
            ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterScreen,
            Background = ViewKit.Brush("DetailCanvasBackgroundBrush")
        };
        window.Loaded += async (_, _) =>
        {
            while (store.IsLoadingData) await Task.Delay(40);
            var roster = AgentConfig.DefaultRoster();
            var busy = new HashSet<string> { roster[1].Id };

            var rows = ViewKit.Column(24);
            rows.Margin = new Thickness(24, 20, 24, 20);

            var clusterRow = ViewKit.Row(36);
            clusterRow.Children.Add(OrchestratorCluster(roster[0], roster[0].Name, [], busy, "0 卫星"));
            clusterRow.Children.Add(OrchestratorCluster(roster[0], roster[0].Name, [roster[1]], busy, "1 卫星"));
            clusterRow.Children.Add(OrchestratorCluster(roster[0], roster[0].Name, [roster[1], roster[2]], busy, "2 卫星"));
            clusterRow.Children.Add(OrchestratorCluster(roster[0], roster[0].Name,
                [roster[1], roster[2], roster[3], roster[4], roster[5]], busy, "5 卫星"));
            rows.Children.Add(clusterRow);

            var stackRow = ViewKit.Row(24);
            stackRow.Children.Add(new IMessageAvatarStack([roster[0], roster[1], roster[2], roster[3], roster[4], roster[5]],
                busy));
            stackRow.Children.Add(new ModelBrandAvatarView(roster[1], roster[1].Name, 28) { IsBusy = true });
            stackRow.Children.Add(new ModelBrandAvatarView(roster[2], roster[2].Name, 28));
            stackRow.Children.Add(new ModelBrandAvatarView(null, "Z", 28));
            rows.Children.Add(stackRow);

            var host = new Grid
            {
                Background = ViewKit.Brush("DetailCanvasBackgroundBrush"),
                Children = { rows }
            };
            window.Content = host;
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }

    private static FrameworkElement OrchestratorCluster(AgentConfig orchestrator, string name,
        IReadOnlyList<AgentConfig> satellites, ICollection<string> busy, string label)
    {
        var column = ViewKit.Column(6);
        column.Children.Add(new IMessageGroupHeaderCluster(orchestrator, name, orchestratorBusy: false,
            satellites, busy, () => { }, () => { }));
        var caption = ViewKit.Caption(label, 10, FontWeights.Normal, "TextTertiaryBrush");
        caption.HorizontalAlignment = HorizontalAlignment.Center;
        column.Children.Add(caption);
        column.VerticalAlignment = VerticalAlignment.Top;
        return column;
    }
}
