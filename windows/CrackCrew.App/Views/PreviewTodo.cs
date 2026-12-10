using System.Windows;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// CRACKCREW_PREVIEW=todo — <see cref="FloatingTodoOverlayView"/> expanded with a mixed-status board.
public static class PreviewTodo
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name != "todo") return false;
        var window = new Window
        {
            Title = "CrackCrew — FloatingTodoOverlayView",
            Width = 420,
            Height = 380,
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
            var room = store.CreateNewRoom("fixture", customMemberIds: [roster[0].Id, roster[1].Id, roster[2].Id]);
            store.UpdateRoom(room.Id, stored => stored.Todos = new ValueList<TaskTodoItem>(
            [
                new TaskTodoItem { Title = "敲定首页 banner 三段文案", Status = TodoItemStatus.Done },
                new TaskTodoItem
                {
                    Title = "重写副标题并同步到 BRIEF", Status = TodoItemStatus.InProgress, AssigneeHandle = roster[0].Handle
                },
                new TaskTodoItem
                {
                    Title = "校对错别字与标点", Status = TodoItemStatus.Pending, AssigneeHandle = roster[2].Handle
                },
                new TaskTodoItem { Title = "生成预览截图给用户确认", Status = TodoItemStatus.Pending }
            ]));

            var overlay = new FloatingTodoOverlayView(room.Id, [], store, new Binding<bool>(true));
            overlay.Margin = new Thickness(24, 20, 24, 20);
            overlay.HorizontalAlignment = HorizontalAlignment.Left;
            overlay.VerticalAlignment = VerticalAlignment.Top;

            var host = new System.Windows.Controls.Grid
            {
                Background = ViewKit.Brush("DetailCanvasBackgroundBrush")
            };
            host.Children.Add(overlay);
            window.Content = host;
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }
}
