using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// The room header and its popover surfaces:
///   CRACKCREW_PREVIEW=header   — RoomHeaderView with the member cluster and caption pill.
///   CRACKCREW_PREVIEW=members  — GroupMembersPopover rendered directly on the popover surface.
///   CRACKCREW_PREVIEW=newtask  — NewTaskCrewPopover rendered directly.
///   CRACKCREW_PREVIEW=undo     — CheckpointUndoPopover rendered directly.
/// (A live Popup is a separate HWND; the screenshot helper renders the window content only, so the
/// popover previews mount the same controls the popovers host.)
/// </summary>
public static class PreviewRoomHeader
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        switch (name)
        {
            case "header":
                ShowHeader(store, screenshot, name);
                return true;
            case "members":
                ShowSurface(store, new GroupMembersPopover(store, new Binding<bool>(false), () => { }, _ => { }),
                    "GroupMembersPopover", screenshot, name);
                return true;
            case "newtask":
                ShowSurface(store, new NewTaskCrewPopover(store, new Binding<HashSet<string>>(["neon"]),
                        new Binding<bool>(false), _ => { }),
                    "NewTaskCrewPopover", screenshot, name);
                return true;
            case "undo":
                ShowSurface(store, new CheckpointUndoPopover(store, new Binding<bool>(true)),
                    "CheckpointUndoPopover", screenshot, name);
                return true;
            default:
                return false;
        }
    }

    private static void ShowHeader(OrchestratorStore store, string? screenshot, string name)
    {
        var header = new RoomHeaderView(store, new Binding<bool>(true), new Binding<bool>(false),
            new Binding<bool>(false), new Binding<bool>(false), new Binding<bool>(false),
            new Binding<bool>(false), "Neon", () => { }, _ => { });
        var window = new Window
        {
            Title = "CrackCrew — RoomHeaderView",
            Width = 880, Height = 120,
            WindowStyle = WindowStyle.None, ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterScreen,
            Background = ViewKit.Brush("DetailCanvasBackgroundBrush"),
            Content = new Border
            {
                Padding = new Thickness(18, 11, 18, 4),
                VerticalAlignment = VerticalAlignment.Top,
                Child = header
            }
        };
        window.Loaded += async (_, _) =>
        {
            while (store.IsLoadingData) await Task.Delay(40);
            ShellFixture.Seed(store);
            await Task.Delay(200);
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
    }

    private static void ShowSurface(OrchestratorStore store, UIElement popover, string title, string? screenshot,
        string name)
    {
        var surface = Popovers.Surface(popover, new Thickness(0));
        var window = new Window
        {
            Title = "CrackCrew — " + title,
            WindowStyle = WindowStyle.None, ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterScreen,
            Background = ViewKit.Brush("DetailCanvasBackgroundBrush"),
            SizeToContent = SizeToContent.WidthAndHeight,
            Content = new Border { Padding = new Thickness(28, 24, 28, 28), Child = surface }
        };
        window.Loaded += async (_, _) =>
        {
            while (store.IsLoadingData) await Task.Delay(40);
            await SeedForPopover(store, name);
            await Task.Delay(250);
            App.Screenshot(window, screenshot, name);
        };
        window.Show();
    }

    private static async Task SeedForPopover(OrchestratorStore store, string name)
    {
        if (name == "undo")
        {
            await SeedUndo(store);
            return;
        }
        ShellFixture.Seed(store);
        if (name == "newtask")
        {
            // The fixture roster's free-pool members make the fold visible.
            var extra = new System.Collections.Generic.List<AgentConfig>(store.Agents)
            {
                new AgentConfig
                {
                    Id = "free-ds-41", Name = "DeepSeek 4.1 Free", Handle = "dsfree", RoleSummary = "免费极速 · 综合问答",
                    Driver = DriverType.OpencodeCLI, ModelId = "opencode/deepseek-v4.1-flash-free",
                    Accent = AgentAccent.Indigo, IsEnabled = true, IsFreeBuiltin = true
                },
                new AgentConfig
                {
                    Id = "free-mimo-26", Name = "MiMo 2.6 Free", Handle = "mimo", RoleSummary = "免费极速 · 轻量推理",
                    Driver = DriverType.OpencodeCLI, ModelId = "opencode/mimo-v2.6-flash-free",
                    Accent = AgentAccent.Cyan, IsEnabled = true, IsFreeBuiltin = true
                }
            };
            store.Agents = new ValueList<AgentConfig>(extra);
        }
    }

    private static async Task SeedUndo(OrchestratorStore store)
    {
        var roster = AgentConfig.DefaultRoster();
        store.Agents = new ValueList<AgentConfig>(roster);
        var room = store.CreateNewRoom("星舰控制台重构", seedWelcome: false,
            customMemberIds: [roster[0].Id, roster[1].Id]);
        store.SelectRoom(room.Id);
        store.UpdateRoom(room.Id, current => current.Messages = new ValueList<ChatMessage>(
        [
            new ChatMessage
            {
                SenderType = MessageSenderType.Agent, AgentId = roster[0].Id, SenderName = roster[0].Name,
                Content = "已重排仪表盘卡片并同步配色。"
            }
        ]));
        // Selecting a room kicks off the store's own (async) checkpoint refresh, which would clear a
        // preview installed right away — install the fake preview once that has settled.
        await Task.Delay(800);
        ViewSupportShell.SetCheckpointPreview(store, room.Id,
            new WorkspaceHistory.UndoPreview("HEAD", null, new ValueList<WorkspaceHistory.Change>(
            [
                new WorkspaceHistory.Change("views/dashboard.swift", WorkspaceHistory.ChangeKind.Modified),
                new WorkspaceHistory.Change("theme/colors.swift", WorkspaceHistory.ChangeKind.Modified),
                new WorkspaceHistory.Change("notes/scratch.md", WorkspaceHistory.ChangeKind.Added)
            ])));
    }
}
