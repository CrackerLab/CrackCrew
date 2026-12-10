using System.Windows;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// CRACKCREW_PREVIEW=sidebar — RoomSidebarView with several rooms: one selected, one running, one
/// carrying a watchdog.
public static class PreviewSidebar
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name != "sidebar") return false;
        var showGalaxy = new Binding<bool>(false);
        var showUsage = new Binding<bool>(false);
        var showNewTaskCrew = new Binding<bool>(false);
        var customNewTaskIds = new Binding<HashSet<string>>([]);
        var showFreeNewTaskMembers = new Binding<bool>(false);

        var sidebar = new RoomSidebarView(store, showGalaxy, showUsage, showNewTaskCrew, customNewTaskIds,
            showFreeNewTaskMembers, () => { });

        var window = new Window
        {
            Title = "CrackCrew — RoomSidebarView",
            Width = 300, Height = 700,
            WindowStyle = WindowStyle.None, ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterScreen,
            Background = ViewKit.Brush("DetailCanvasBackgroundBrush"),
            Content = sidebar
        };
        window.Loaded += async (_, _) =>
        {
            while (store.IsLoadingData) await Task.Delay(40);
            ShellFixture.Seed(store);
            await Task.Delay(200);
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }
}

/// CRACKCREW_PREVIEW=galaxy — GalaxyView over a handful of seeded stars, edges and nebulae.
public static class PreviewGalaxy
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name != "galaxy") return false;
        var galaxy = new GalaxyView(store, () => { }, roomId => { });
        var window = new Window
        {
            Title = "CrackCrew — GalaxyView",
            Width = 1040, Height = 680,
            WindowStyle = WindowStyle.None, ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterScreen,
            Content = galaxy
        };
        window.Loaded += async (_, _) =>
        {
            while (store.IsLoadingData) await Task.Delay(40);
            var roster = AgentConfig.DefaultRoster();
            store.Agents = new ValueList<AgentConfig>(roster);
            var plan = store.CreateNewRoom("星舰控制台重构", seedWelcome: false, customMemberIds:
                [roster[0].Id, roster[1].Id]);
            var ops = store.CreateNewRoom("移动端适配排查", seedWelcome: false, customMemberIds: [roster[0].Id]);
            store.SelectRoom(plan.Id);
            ShellFixture.SeedGalaxy(store, [plan.Id, ops.Id]);
            await Task.Delay(250);
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }
}
