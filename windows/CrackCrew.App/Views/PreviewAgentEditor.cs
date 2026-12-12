using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// CRACKCREW_PREVIEW=agent-editor / agent-editor-edit — `AgentEditorSheet` for a new colleague and
/// for editing the first roster entry (Neon).
public static class PreviewAgentEditor
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name is not ("agent-editor" or "agent-editor-edit")) return false;
        var editing = name == "agent-editor-edit" ? AgentConfig.DefaultRoster()[0] : null;
        var view = new AgentEditorSheet(store, editing);
        var window = new SheetWindow(view) { Title = "CrackCrew — AgentEditorSheet" };
        window.Loaded += async (_, _) =>
        {
            await PreviewFixtures.SeedAsync(store);
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }
}
