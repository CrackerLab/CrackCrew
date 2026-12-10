using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// CRACKCREW_PREVIEW=timeline — <see cref="ChatTimelineView"/> against a seeded fixture room: user
/// message, finished agent bubbles, a streaming live bubble and enough rows to scroll, with the
/// load-more button and the edge fade mask active.
public static class PreviewTimeline
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name != "timeline") return false;
        var window = new Window
        {
            Title = "CrackCrew — ChatTimelineView",
            Width = 920,
            Height = 640,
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
            var room = store.CreateNewRoom("fixture", customMemberIds: [roster[0].Id, roster[1].Id]);

            var filler = new System.Collections.Generic.List<ChatMessage>();
            for (var index = 0; index < 24; index++)
            {
                filler.Add(new ChatMessage
                {
                    SenderType = index % 2 == 0 ? MessageSenderType.User : MessageSenderType.Agent,
                    SenderName = index % 2 == 0 ? "我" : roster[index % 2].Name,
                    AgentId = index % 2 == 0 ? null : roster[index % 2].Id,
                    Content = index % 2 == 0 ? $"第 {index / 2 + 1} 轮需求描述。" : $"第 {index / 2 + 1} 轮的处理结果。",
                    Timestamp = DateTimeOffset.Now.AddMinutes(-30 + index),
                    DurationSeconds = index % 2 == 0 ? null : 4.2
                });
            }

            var liveMessage = new ChatMessage
            {
                SenderType = MessageSenderType.Agent,
                AgentId = roster[0].Id,
                SenderName = roster[0].Name,
                Content = "",
                ThinkingContent = "正在整理上一轮的结论……",
                IsStreaming = true,
                ResolvedModel = "gemini-4-neon-high",
                Timestamp = DateTimeOffset.Now
            };
            var live = new LiveChatMessage(liveMessage, room.Id, startedAt: DateTimeOffset.Now.AddSeconds(-8));
            live.Append(new PendingChatEvents.Batch
            {
                Thinking = "正在整理上一轮的结论……",
                LiveUsage = new TokenUsageSnapshot { ThinkingTokens = 42 }
            });

            var messages = new ValueList<ChatMessage>(filler) { liveMessage };
            store.UpdateRoom(room.Id, stored => stored.Messages = messages);

            var timeline = new ChatTimelineView(store,
                new Binding<bool>(true), new Binding<Dictionary<Guid, Guid>>([]),
                new Binding<Guid?>(null), new Binding<Dictionary<Guid, int>>([]))
            {
                DetailWidth = 860
            };
            var host = new Grid { Background = ViewKit.Brush("DetailCanvasBackgroundBrush") };
            host.Children.Add(timeline);
            window.Content = host;
            await Task.Delay(300);
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }
}
