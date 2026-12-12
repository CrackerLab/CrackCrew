using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// CRACKCREW_PREVIEW=settings / settings-agents / settings-memory / settings-storage /
/// settings-feedback / settings-about — the settings sheet of <see cref="SettingsSheetView"/> on
/// the given tab, hosted in a real <see cref="SheetWindow"/>.
public static class PreviewSettings
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        var tab = name switch
        {
            "settings" or "settings-general" => SettingsTab.General,
            "settings-agents" => SettingsTab.Agents,
            "settings-memory" => SettingsTab.MemoryAndSkills,
            "settings-storage" => SettingsTab.Storage,
            "settings-feedback" => SettingsTab.Feedback,
            "settings-about" => SettingsTab.About,
            _ => (SettingsTab?)null
        };
        if (tab is not { } selected) return false;

        PreviewFixtures.WriteLibrary(store);
        var view = new SettingsSheetView(store);
        var window = new SheetWindow(view) { Title = "CrackCrew — SettingsSheetView" };
        window.Loaded += async (_, _) =>
        {
            await PreviewFixtures.SeedAsync(store);
            view.ShowTab(selected);
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }
}
