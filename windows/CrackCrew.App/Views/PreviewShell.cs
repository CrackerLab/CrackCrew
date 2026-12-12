using System.Windows;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// Shared fixture seeding for the shell previews: a roster, several rooms (one with a watchdog, one
/// running), todos, usage entries and a small galaxy snapshot.
/// </summary>
internal static class ShellFixture
{
    internal static AgentConfig[] Roster { get; private set; } = [];

    internal static void Seed(OrchestratorStore store)
    {
        var roster = AgentConfig.DefaultRoster();
        Roster = [.. roster];
        store.Agents = new ValueList<AgentConfig>(roster);
        store.DefaultCrewIds = new ValueList<string>(roster.Select(agent => agent.Id));

        var plan = store.CreateNewRoom("星舰控制台重构", seedWelcome: false,
            customMemberIds: [roster[0].Id, roster[1].Id]);
        store.UpdateRoom(plan.Id, room => room.Todos = new ValueList<TaskTodoItem>(
        [
            new TaskTodoItem { Title = "梳理导航层级", Status = TodoItemStatus.Done },
            new TaskTodoItem { Title = "重排仪表盘卡片", Status = TodoItemStatus.Done, AssigneeHandle = "gpt" },
            new TaskTodoItem { Title = "统一配色与圆角", Status = TodoItemStatus.InProgress, AssigneeHandle = "neon" }
        ]));

        var ops = store.CreateNewRoom("移动端适配排查", seedWelcome: false,
            customMemberIds: [roster[0].Id, roster[2].Id]);
        store.UpdateRoom(ops.Id, room => room.Watchdog = new WatchdogConfig
        {
            IsEnabled = true,
            TargetAgentId = roster[0].Id,
            SupervisorAgentId = roster[1].Id,
            IntervalMinutes = 30,
            MaxRestarts = 3,
            RestartsUsed = 1,
            NextCheckAt = DateTimeOffset.Now.AddMinutes(12)
        });
        // The room is mid-run: one member is thinking.
        ViewSupportShell.SetRuntimeState(store,
            new AgentRuntimeState.Thinking(DateTimeOffset.Now.AddSeconds(-40), "执行中..."), roster[0].Id, ops.Id);

        _ = store.CreateNewRoom("周末复习计划", seedWelcome: false, customMemberIds: [roster[2].Id]);

        store.UsageEntries = new ValueList<UsageLedgerEntry>(
        [
            new UsageLedgerEntry
            {
                RoomId = plan.Id, RoomTitle = plan.Title, AgentId = roster[0].Id, AgentName = roster[0].Name,
                Driver = roster[0].Driver, ModelId = roster[0].ModelId,
                Usage = new TokenUsageSnapshot
                    { InputTokens = 18400, CacheReadTokens = 12100, OutputTokens = 2600, TotalTokens = 21000 },
                DurationSeconds = 42
            },
            new UsageLedgerEntry
            {
                RoomId = plan.Id, RoomTitle = plan.Title, AgentId = roster[1].Id, AgentName = roster[1].Name,
                Driver = roster[1].Driver, ModelId = roster[1].ModelId,
                Usage = new TokenUsageSnapshot
                    { InputTokens = 9200, CacheReadTokens = 6100, OutputTokens = 1900, TotalTokens = 11100 },
                DurationSeconds = 31
            }
        ]);

        store.SelectRoom(plan.Id);
        SeedGalaxy(store, [plan.Id, ops.Id]);
    }

    internal static void SeedGalaxy(OrchestratorStore store, IReadOnlyList<Guid> roomIds)
    {
        var now = DateTimeOffset.Now;
        var rooms = roomIds.Select(id => id.ToString("D")).ToList();

        GalaxyNode Node(string id, GalaxyNodeKind kind, string title, string summary, double x, double y,
            double importance, string clusterId, string clusterLabel, int degree, string? roomId = null,
            string? filePath = null) => new GalaxyNode
        {
            Id = id, Kind = kind, Title = title, Summary = summary, ClusterId = clusterId,
            ClusterLabel = clusterLabel, PosX = x, PosY = y, Importance = importance, UpdatedAt = now,
            Degree = degree, RoomId = roomId, FilePath = filePath
        };

        var nodes = new ValueList<GalaxyNode>(
        [
            Node("mem-1", GalaxyNodeKind.Memory, "全局记忆 MEMORY.md", "团队偏好与长期约定", -420, -260, 2.6,
                "c-memory", "长期记忆", 3),
            Node("mem-2", GalaxyNodeKind.Memory, "视觉规范摘要", "配色、圆角与字号的共识", -300, -170, 1.4,
                "c-memory", "长期记忆", 2),
            Node("task-1", GalaxyNodeKind.Task, "星舰控制台重构", "导航层级、仪表盘与配色统一", 260, -180, 2.2,
                "c-task", "进行中的任务", 4, rooms[0]),
            Node("task-2", GalaxyNodeKind.Task, "移动端适配排查", "断点、滚动与触控目标排查", 430, -40, 1.7,
                "c-task", "进行中的任务", 3, rooms.ElementAtOrDefault(1)),
            Node("doc-1", GalaxyNodeKind.Doc, "notes/BRIEF.md", "本轮共识摘要与下一步", 180, 120, 1.3,
                "c-task", "进行中的任务", 2, rooms[0], "notes/BRIEF.md"),
            Node("doc-2", GalaxyNodeKind.Doc, "dashboard-redesign.md", "仪表盘重排方案草稿", 90, 260, 1.1,
                "c-task", "进行中的任务", 1, rooms[0], "docs/dashboard-redesign.md"),
            Node("doc-3", GalaxyNodeKind.Doc, "breakpoints.md", "移动端断点清单", 520, 140, 0.9,
                "c-task", "进行中的任务", 1, rooms.ElementAtOrDefault(1)),
            Node("skill-1", GalaxyNodeKind.Skill, "ppt-outline-skill", "大纲式幻灯片生成", -160, 320, 1.5,
                "c-skill", "共享 Skill", 2),
            Node("skill-2", GalaxyNodeKind.Skill, "repo-audit-skill", "仓库结构与风险审计", -60, 430, 1.1,
                "c-skill", "共享 Skill", 1),
            Node("mem-3", GalaxyNodeKind.Memory, "发布流程备忘", "版本号、标签与公告模板", -520, -60, 1.2,
                "c-memory", "长期记忆", 2),
            Node("doc-4", GalaxyNodeKind.Doc, "README.md", "仓库入口文档", 300, 320, 0.8,
                "c-task", "进行中的任务", 1),
            Node("task-3", GalaxyNodeKind.Task, "周末复习计划", "隔周复习清单与提醒", -420, 220, 1.2,
                "c-skill", "共享 Skill", 1)
        ]);

        GalaxyEdge Edge(string from, string to, double weight, string relation) => new GalaxyEdge
            { SourceId = from, TargetId = to, Weight = weight, Relation = relation };

        var edges = new ValueList<GalaxyEdge>(
        [
            Edge("mem-1", "task-1", 0.8, "引用"),
            Edge("mem-2", "task-1", 0.6, "引用"),
            Edge("task-1", "doc-1", 0.9, "产出"),
            Edge("task-1", "doc-2", 0.7, "产出"),
            Edge("task-2", "doc-3", 0.7, "产出"),
            Edge("task-2", "task-1", 0.4, "同主题"),
            Edge("skill-1", "doc-2", 0.5, "装配"),
            Edge("skill-2", "doc-3", 0.4, "装配"),
            Edge("mem-3", "task-2", 0.3, "引用"),
            Edge("task-3", "skill-1", 0.3, "使用")
        ]);

        GalaxyCluster Cluster(string id, string label, int colorIndex, double x, double y, double radius, int count) =>
            new GalaxyCluster
                { Id = id, Label = label, ColorIndex = colorIndex, CenterX = x, CenterY = y, Radius = radius, NodeCount = count };

        var clusters = new ValueList<GalaxyCluster>(
        [
            Cluster("c-memory", "长期记忆", 0, -410, -160, 190, 3),
            Cluster("c-task", "进行中的任务", 1, 280, 80, 240, 7),
            Cluster("c-skill", "共享 Skill", 3, -190, 340, 160, 3)
        ]);

        store.GalaxySnapshot = new GalaxySnapshot(nodes, edges, clusters, now);
    }
}

/// CRACKCREW_PREVIEW=shell — the full MainWindowView against the fixture store. The placeholder
/// child views (timeline, composer, todo overlay) render empty; that is expected until their ports
/// land.
public static class PreviewShell
{
    public static bool TryShow(string name, OrchestratorStore store, string? screenshot)
    {
        if (name != "shell") return false;
        var window = new MainWindowView(store);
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
