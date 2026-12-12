using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using CrackCrew.Core;
using Input = System.Windows.Input;

namespace CrackCrew.App.Views;

/// <summary>
/// SheetsView.swift — `MemoryAndSkillsSheet`: the global memory editor and the shared skills
/// library, one segmented control to switch between the two. Both tabs read from the workspace
/// off the main thread (`loadMemoryAndSkillsAsync`); the editor keeps its instance across
/// rebuilds so typing survives a store refresh.
/// </summary>
public sealed class MemoryAndSkillsSheet : StoreView
{
    private int _selectedTab;
    private string _memoryText = "";
    private List<string> _skillNames = [];

    private readonly SegmentedPicker _tabs = null!;
    private readonly SpacedPanel _content = null!;
    private readonly PlaceholderTextBox _memoryEditor = null!;

    public MemoryAndSkillsSheet(OrchestratorStore store) : base(store)
    {
        _tabs = new SegmentedPicker("全局记忆", "共享 Skill (0)");
        _tabs.Container.Width = 260;
        _tabs.SelectedIndexChanged += index =>
        {
            _selectedTab = index;
            Update();
        };

        _memoryEditor = new PlaceholderTextBox("", multiline: true);
        _memoryEditor.Editor!.TextChanged += (_, _) => _memoryText = _memoryEditor.Editor!.Text;

        var header = ViewKit.Row(8);
        header.Children.Add(_tabs.Container);
        header.Children.Add(ViewKit.Spacer());
        var close = ViewKit.TextButton("关闭", 13, FontWeights.Normal, "TextSecondaryBrush", new Thickness(4, 2, 4, 2));
        close.Click += (_, _) => Close();
        header.Children.Add(close);

        _content = ViewKit.Column(14);
        var root = ViewKit.Column(14).With(header, _content);

        Content = new Border
        {
            Padding = new Thickness(22),
            Background = ViewKit.Brush("SheetBackgroundBrush"),
            Width = 540,
            Height = 440,
            Child = root
        };

        // `.onAppear` — memory and skills load off the main thread, like `loadMemoryAndSkillsAsync`.
        _ = LoadAsync();
    }

    /// Preview support: shows a tab without user interaction.
    public void ShowTab(int index)
    {
        _selectedTab = index;
        Update();
    }

    protected override void Update()
    {
        _tabs.SetLabels("全局记忆", $"共享 Skill ({_skillNames.Count})");
        _content.Children.Clear();
        if (_selectedTab == 0) _content.Children.Add(MemoryTab());
        else _content.Children.Add(SkillsTab());
    }

    // MARK: - Tab 0 — 全局记忆

    private FrameworkElement MemoryTab()
    {
        var description = new TextBlock
        {
            Text = "这里的个人偏好、称呼与常用背景会自动同步给所有任务中的全部 AI 成员。",
            FontSize = 12,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            TextWrapping = TextWrapping.Wrap
        };

        var editorCard = SheetControls.ChatCard(_memoryEditor, 12, new Thickness(10));

        var footer = ViewKit.Row(8);
        footer.Children.Add(ViewKit.Spacer());
        var save = new Border
        {
            CornerRadius = new CornerRadius(14),
            Background = ViewKit.Brush("UserBubbleBlueBrush"),
            Padding = new Thickness(16, 7, 16, 7),
            Cursor = Input.Cursors.Hand,
            Child = new TextBlock
            {
                Text = "保存并同步",
                FontSize = 13,
                FontWeight = FontWeights.Medium,
                Foreground = Brushes.White
            }
        };
        save.MouseLeftButtonUp += (_, _) =>
        {
            Store.SaveGlobalMemoryAndSync(_memoryText);
            Close();
        };
        footer.Children.Add(save);

        return ViewKit.Column(14).With(description, editorCard, footer);
    }

    // MARK: - Tab 1 — 共享 Skill

    private FrameworkElement SkillsTab()
    {
        var description = new TextBlock
        {
            Text = "把任意包含 SKILL.md 的技能目录放入共享库，Neon、GPT、DeepSeek 会自动共享生效。",
            FontSize = 12,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            TextWrapping = TextWrapping.Wrap
        };

        FrameworkElement list;
        if (_skillNames.Count == 0)
        {
            var empty = ViewKit.Column(8);
            empty.HorizontalAlignment = HorizontalAlignment.Center;
            empty.VerticalAlignment = VerticalAlignment.Center;
            var tray = Icons.Element("tray", 24, ViewKit.Brush("TextTertiaryBrush"));
            tray.FontWeight = FontWeights.Light;
            empty.Children.Add(tray);
            empty.Children.Add(new TextBlock
            {
                Text = "暂无共享 Skill",
                FontSize = 13,
                FontWeight = FontWeights.Medium,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                TextAlignment = TextAlignment.Center
            });
            empty.Children.Add(new TextBlock
            {
                Text = "打开目录并放入包含 SKILL.md 的文件夹即可生效",
                FontSize = 11.5,
                Foreground = ViewKit.Brush("TextTertiaryBrush"),
                TextAlignment = TextAlignment.Center
            });
            var holder = new Grid { MinHeight = 150 };
            holder.Children.Add(empty);
            list = SheetControls.ChatCard(holder, 12);
        }
        else
        {
            var rows = ViewKit.Column(0);
            foreach (var skill in _skillNames)
            {
                var row = ViewKit.Row(8);
                row.Children.Add(Icons.Element("sparkles", 12, ViewKit.Brush("AppleBlueBrush")));
                row.Children.Add(new TextBlock
                {
                    Text = skill,
                    FontSize = 13,
                    FontWeight = FontWeights.Medium,
                    Foreground = ViewKit.Brush("TextPrimaryBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                });
                row.Children.Add(ViewKit.Spacer());
                row.Children.Add(new TextBlock
                {
                    Text = "全员共享",
                    FontSize = 11,
                    Foreground = ViewKit.Brush("AppleGreenBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                });
                rows.Children.Add(new Border
                {
                    Padding = new Thickness(12, 8, 12, 8),
                    Child = row
                });
            }
            list = SheetControls.ChatCard(new ScrollViewer
            {
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Content = rows,
                MaxHeight = 280
            }, 12);
        }

        var footer = ViewKit.Row(8);
        var refresh = ViewKit.TextButton("刷新", 12, FontWeights.Normal, "TextSecondaryBrush", new Thickness(4, 2, 4, 2));
        refresh.Click += (_, _) => _ = RefreshSkillsAsync();
        footer.Children.Add(refresh);
        footer.Children.Add(ViewKit.Spacer());

        var open = new Border
        {
            CornerRadius = new CornerRadius(14),
            Background = ViewKit.Brush("UserBubbleBlueBrush"),
            Padding = new Thickness(14, 7, 14, 7),
            Cursor = Input.Cursors.Hand,
            Child = ViewKit.Row(5).With(
                Icons.Element("folder", 12, Brushes.White),
                new TextBlock
                {
                    Text = "打开共享 Skill 目录",
                    FontSize = 12.5,
                    FontWeight = FontWeights.Medium,
                    Foreground = Brushes.White,
                    VerticalAlignment = VerticalAlignment.Center
                })
        };
        open.MouseLeftButtonUp += (_, _) => Store.OpenSharedSkillsFolder();
        footer.Children.Add(open);

        return ViewKit.Column(14).With(description, list, footer);
    }

    private async Task LoadAsync()
    {
        var memory = await Store.Workspace.ReadGlobalMemoryAsync();
        var skills = await Store.Workspace.ListSharedSkillNamesAsync();
        MainActor.Post(() =>
        {
            _memoryText = memory;
            _skillNames = skills;
            if (_memoryEditor.Editor!.Text.Length == 0) _memoryEditor.Editor!.Text = memory;
            Update();
        });
    }

    /// `refreshSkillsAsync` — reloads just the skill list.
    private async Task RefreshSkillsAsync()
    {
        var skills = await Store.Workspace.ListSharedSkillNamesAsync();
        MainActor.Post(() =>
        {
            _skillNames = skills;
            Update();
        });
    }

    private void Close() => Window.GetWindow(this)?.Close();
}
