using System.Windows;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// CRACKCREW_PREVIEW=composer — <see cref="MessageComposerView"/> with the @mention popup open
/// (input text "@de" against the fixture roster) and a live store room.
public static class PreviewComposer
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name != "composer") return false;
        var window = new Window
        {
            Title = "CrackCrew — MessageComposerView",
            Width = 700,
            Height = 340,
            WindowStyle = WindowStyle.None,
            ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterScreen,
            Background = ViewKit.Brush("DetailCanvasBackgroundBrush")
        };
        window.Loaded += async (_, _) =>
        {
            while (store.IsLoadingData) await Task.Delay(40);
            var roster = AgentConfig.DefaultRoster();
            store.Agents = new ValueList<AgentConfig>(roster);
            var room = store.CreateNewRoom("fixture",
                customMemberIds: [roster[0].Id, roster[1].Id, roster[2].Id]);

            var inputText = new Binding<string>("@de");
            var composer = new MessageComposerView(store, inputText,
                new Binding<int>(0), new Binding<string?>(null), new Binding<bool>(false),
                roster[0].Name);
            composer.VerticalAlignment = VerticalAlignment.Bottom;
            composer.Margin = new Thickness(20, 8, 20, 16);

            var host = new System.Windows.Controls.Grid
            {
                Background = ViewKit.Brush("DetailCanvasBackgroundBrush")
            };
            host.Children.Add(composer);
            window.Content = host;
            await Task.Delay(300);
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }
}
