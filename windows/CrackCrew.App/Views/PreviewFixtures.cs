using System.IO;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// Fixture data shared by the settings-family previews: the default roster, a default crew, a room
/// with a short conversation, and the workspace library files (MEMORY.md + two shared skills).
/// </summary>
public static class PreviewFixtures
{
    /// Seeds agents, the default crew and the current room once the store finished loading.
    public static async Task<List<AgentConfig>> SeedAsync(OrchestratorStore store)
    {
        while (store.IsLoadingData) await Task.Delay(40);
        var roster = AgentConfig.DefaultRoster();
        store.Agents = new ValueList<AgentConfig>(roster);
        store.DefaultCrewIds = new ValueList<string>(["neon", "gpt", "deepseek"]);
        var room = store.CreateNewRoom("季度营销网站改版", customMemberIds: ["neon", "gpt", "deepseek"]);
        store.UpdateRoom(room.Id, stored =>
        {
            stored.Messages.Add(new ChatMessage
            {
                SenderType = MessageSenderType.User,
                SenderName = "我",
                Content = "帮我把落地页首屏改成深色风格，转化按钮保持在首屏最显眼的位置，文案先沿用现有版本。"
            });
            stored.Messages.Add(new ChatMessage
            {
                SenderType = MessageSenderType.Agent,
                AgentId = "neon",
                SenderName = "Neon",
                Content = "收到。我先出一版深色首屏的布局方案：背景 #0B0B0F，标题 32pt，转化按钮右上第二行居中。"
            });
        });
        return roster;
    }

    /// Writes MEMORY.md and two shared skills into the fixture workspace (synchronous, before any
    /// view loads them).
    public static void WriteLibrary(OrchestratorStore store)
    {
        try
        {
            File.WriteAllText(store.Workspace.GlobalMemoryURL,
                "## 个人偏好\n- 沟通直接，先结论后细节\n- 代码注释用中文\n\n## 常用背景\n- 团队使用季度 OKR\n");
            Directory.CreateDirectory(store.Workspace.SharedSkillsURL);
            WriteSkill(store.Workspace.SharedSkillsURL, "ppt-polish", "PPT 页面润色：统一字号、留白与配色。");
            WriteSkill(store.Workspace.SharedSkillsURL, "release-notes", "按 Keep a Changelog 格式整理发版说明。");
        }
        catch
        {
            // Fixture-only files; failures just leave the lists empty.
        }
    }

    private static void WriteSkill(string skillsRoot, string name, string description)
    {
        var directory = Path.Combine(skillsRoot, name);
        Directory.CreateDirectory(directory);
        File.WriteAllText(Path.Combine(directory, "SKILL.md"),
            $"# {name}\n\n{description}\n");
    }
}
