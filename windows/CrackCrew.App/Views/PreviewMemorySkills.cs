using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// CRACKCREW_PREVIEW=memory-skills / memory-skills-skills — the `MemoryAndSkillsSheet` on the
/// memory tab and on the shared-skills tab (with two fixture skills in the workspace).
public static class PreviewMemorySkills
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name is not ("memory-skills" or "memory-skills-skills")) return false;
        PreviewFixtures.WriteLibrary(store);
        var view = new MemoryAndSkillsSheet(store);
        if (name == "memory-skills-skills") view.ShowTab(1);
        var window = new SheetWindow(view) { Title = "CrackCrew — MemoryAndSkillsSheet" };
        window.Loaded += async (_, _) =>
        {
            await PreviewFixtures.SeedAsync(store);
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }
}
