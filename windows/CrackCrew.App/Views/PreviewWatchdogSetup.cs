using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// CRACKCREW_PREVIEW=watchdog-setup — the `WatchdogSetupSheet` against a seeded room, so the
/// pickers and the goal field show real fixture data.
public static class PreviewWatchdogSetup
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name != "watchdog-setup") return false;
        // The sheet seeds itself from the current room, so it is swapped in after the fixture room
        // exists (the placeholder keeps the SheetWindow sized meanwhile).
        var window = new SheetWindow(new System.Windows.Controls.Grid { MinWidth = 480, MinHeight = 420 })
        {
            Title = "CrackCrew — WatchdogSetupSheet"
        };
        window.Loaded += async (_, _) =>
        {
            await PreviewFixtures.SeedAsync(store);
            window.Content = new WatchdogSetupSheet(store);
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }
}
