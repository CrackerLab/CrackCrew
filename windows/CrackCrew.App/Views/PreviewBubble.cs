using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// CRACKCREW_PREVIEW=bubble — one of each chat message shape of <see cref="MessageBubbleView"/>:
/// the user bubble, a full agent surface (thinking chain, activities, usage, file cards, relay), an
/// error surface, the watchdog card, a system notice, and a live streaming bubble. The controls are
/// constructed directly with model objects.
public static class PreviewBubble
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name != "bubble") return false;
        var window = new Window
        {
            Title = "CrackCrew — MessageBubbleView",
            Width = 980,
            Height = 900,
            WindowStyle = WindowStyle.None,
            ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterScreen,
            Background = ViewKit.Brush("DetailCanvasBackgroundBrush")
        };
        window.Loaded += async (_, _) =>
        {
            while (store.IsLoadingData) await Task.Delay(40);
            var roster = AgentConfig.DefaultRoster();
            var neon = roster[0];
            var gpt = roster[1];

            var list = new StackPanel { Margin = new Thickness(22, 16, 22, 16) };

            // User bubble.
            list.Children.Add(Spaced(new MessageBubbleView(new ChatMessage
            {
                SenderType = MessageSenderType.User,
                SenderName = "我",
                Content = "把首页 banner 的文案润色一下，突出**效率提升**，再补一句 slogan。",
                Timestamp = DateTimeOffset.Now.AddMinutes(-9)
            }, null, isOrchestrator: false, canvasWidth: 900)));

            // Full agent surface: thinking chain + activities + markdown + file cards + usage.
            var full = new ChatMessage
            {
                SenderType = MessageSenderType.Agent,
                AgentId = neon.Id,
                SenderName = neon.Name,
                Content = "已经改好三处文案：\n\n- 主标题换成 **效率即创造力**\n- 副标题压到 14 字，保留 `团队协作` 关键词\n- slogan 见附件 `banner-copy.md`\n\n参考 [our style guide](https://example.com/style)。",
                ThinkingContent = "先读了一遍现有 banner：主标题偏功能导向，副标题过长。我按品牌调性重写了三段，并保留原来的 CTA 位置。",
                Activities =
                [
                    new ToolActivity { Label = "读取 notes/BRIEF.md" },
                    new ToolActivity { Label = "编辑 banner-copy.md" },
                    new ToolActivity { Label = "整理三段备选文案" }
                ],
                FileCards =
                [
                    new FileCardItem { FileName = "banner-copy.md", SizeBytes = 2_431 },
                    new FileCardItem { FileName = "preview.png", SizeBytes = 184_320 }
                ],
                Usage = new TokenUsageSnapshot
                {
                    InputTokens = 42_000, OutputTokens = 3_120, CacheReadTokens = 38_000, TotalTokens = 45_120
                },
                ResolvedModel = "gemini-4-neon-high",
                ResolvedReasoningEffort = "high",
                DurationSeconds = 12.4,
                Timestamp = DateTimeOffset.Now.AddMinutes(-6)
            };
            list.Children.Add(Spaced(new MessageBubbleView(full, neon, isOrchestrator: true, canvasWidth: 900,
                onOpenFile: card => store.OpenFileCard(card))));

            // Relay line.
            list.Children.Add(Spaced(new MessageBubbleView(new ChatMessage
            {
                SenderType = MessageSenderType.Agent,
                AgentId = neon.Id,
                SenderName = neon.Name,
                Content = "文案初稿完成，转交工程侧核对接稿。",
                RelayTarget = gpt.Handle,
                Timestamp = DateTimeOffset.Now.AddMinutes(-5)
            }, neon, isOrchestrator: true, canvasWidth: 900)));

            // Error surface.
            list.Children.Add(Spaced(new MessageBubbleView(new ChatMessage
            {
                SenderType = MessageSenderType.Agent,
                AgentId = gpt.Id,
                SenderName = gpt.Name,
                Content = "执行出错：模型服务返回 429，稍后重试。",
                IsError = true,
                Timestamp = DateTimeOffset.Now.AddMinutes(-4),
                DurationSeconds = 3.1
            }, gpt, isOrchestrator: false, canvasWidth: 900)));

            // Watchdog card.
            list.Children.Add(Spaced(new MessageBubbleView(new ChatMessage
            {
                SenderType = MessageSenderType.Watchdog,
                SenderName = "定时监工",
                Content = "巡检完成：@gpt 已恢复正常响应，本轮无需重启。",
                Timestamp = DateTimeOffset.Now.AddMinutes(-2)
            }, null, isOrchestrator: false, canvasWidth: 900)));

            // System notice.
            list.Children.Add(Spaced(new MessageBubbleView(new ChatMessage
            {
                SenderType = MessageSenderType.System,
                SenderName = "系统",
                Content = "@deepseek 加入了任务群组",
                Timestamp = DateTimeOffset.Now.AddMinutes(-1)
            }, null, isOrchestrator: false, canvasWidth: 900)));

            // Live streaming bubble.
            var liveMessage = new ChatMessage
            {
                SenderType = MessageSenderType.Agent,
                AgentId = neon.Id,
                SenderName = neon.Name,
                Content = "",
                ThinkingContent = "先看 BRIEF 和上一轮改动记录，确定要改的三处文案……",
                IsStreaming = true,
                ResolvedModel = "gemini-4-neon-high",
                ResolvedReasoningEffort = "high",
                Timestamp = DateTimeOffset.Now.AddSeconds(-47)
            };
            var live = new LiveChatMessage(liveMessage, Guid.NewGuid(), startedAt: DateTimeOffset.Now.AddSeconds(-47));
            live.Append(new PendingChatEvents.Batch
            {
                Thinking = "先看 BRIEF 和上一轮改动记录，确定要改的三处文案……",
                LiveUsage = new TokenUsageSnapshot { ThinkingTokens = 28 }
            });
            live.Append(new PendingChatEvents.Batch { Activities = ["读取 notes/BRIEF.md"] });
            list.Children.Add(Spaced(new LiveMessageBubble(live, neon, isOrchestrator: true, 900,
                card => store.OpenFileCard(card), () => { })));

            window.Content = new ScrollViewer
            {
                Background = ViewKit.Brush("DetailCanvasBackgroundBrush"),
                Content = list,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto
            };
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
        return true;
    }

    private static FrameworkElement Spaced(FrameworkElement element)
    {
        element.Margin = new Thickness(0, 0, 0, 16);
        return element;
    }
}
