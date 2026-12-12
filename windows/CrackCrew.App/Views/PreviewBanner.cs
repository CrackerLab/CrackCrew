using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// CRACKCREW_PREVIEW=banner — the watchdog HUD pill of <see cref="WatchdogBannerView"/>. The review
/// island and the proposal card need a live run; the checks cover those code paths.
public static class PreviewBanner
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name != "banner") return false;
        var window = new Window
        {
            Title = "CrackCrew — WatchdogBannerView",
            Width = 760, Height = 96,
            WindowStyle = WindowStyle.None, ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterScreen,
            Background = ViewKit.Brush("DetailCanvasBackgroundBrush"),
            Content = new WatchdogBannerView(store)
        };
        window.Loaded += async (_, _) =>
        {
            while (store.IsLoadingData) await Task.Delay(40);
            var roster = AgentConfig.DefaultRoster();
            store.Agents = new ValueList<AgentConfig>(roster);
            var room = store.CreateNewRoom("fixture", customMemberIds: [roster[0].Id, roster[1].Id]);
            store.UpdateRoom(room.Id, stored => stored.Watchdog = new WatchdogConfig
            {
                IsEnabled = true,
                TargetAgentId = roster[0].Id,
                SupervisorAgentId = roster[1].Id,
                IntervalMinutes = 30,
                MaxRestarts = 3,
                RestartsUsed = 1,
                NextCheckAt = DateTimeOffset.Now.AddMinutes(12)
            });
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }
}
