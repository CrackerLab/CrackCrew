using System.Diagnostics;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using CrackCrew.Core;
using Input = System.Windows.Input;

namespace CrackCrew.App.Views;

/// <summary>The six sections of the settings sheet (`SettingsTab` in SettingsSheetView.swift).</summary>
public enum SettingsTab
{
    General,
    Agents,
    MemoryAndSkills,
    Storage,
    Feedback,
    About
}

public static class SettingsTabExtensions
{
    public static string Title(this SettingsTab tab) => tab switch
    {
        SettingsTab.General => "通用",
        SettingsTab.Agents => "AI 成员",
        SettingsTab.MemoryAndSkills => "记忆与 Skill",
        SettingsTab.Storage => "存储与数据",
        SettingsTab.Feedback => "Bug 反馈",
        _ => "关于 CrackCrew"
    };

    /// SF Symbol names kept for parity; unmapped names fall back inside <see cref="Icons.Element"/>.
    public static string IconName(this SettingsTab tab) => tab switch
    {
        SettingsTab.General => "gearshape",
        SettingsTab.Agents => "person.2",
        SettingsTab.MemoryAndSkills => "sparkles.rectangle.stack",
        SettingsTab.Storage => "internaldrive",
        SettingsTab.Feedback => "ladybug",
        _ => "info.circle"
    };
}

/// <summary>
/// SettingsSheetView.swift — the native two-column settings sheet: an Apple-Settings style sidebar
/// on the left, the detail pane on the right. Nested sheets (agent editor, watchdog setup) open as
/// their own modal <see cref="SheetWindow"/>s, exactly like `.sheet(isPresented:)`.
/// </summary>
public sealed class SettingsSheetView : StoreView
{
    private SettingsTab _selectedTab = SettingsTab.General;
    private string _memoryText = "";
    private List<string> _skillNames = [];
    private bool _showFreeDefaultCrew;
    private bool _showFreeAgentsSection;
    private bool _copiedQQGroupNumber;
    private bool _copiedEnvInfo;

    private readonly PlaceholderTextBox _memoryEditor = null!;
    private readonly SpacedPanel _tabRows = null!;
    private readonly TextBlock _headerTitle = null!;
    private readonly ContentControl _detailHost = null!;
    private readonly Grid _root = null!;

    private static readonly string QQGroupNumber = "1135123492";
    private const string GitHubIssuesURL = "https://github.com/CrackerLab/CrackCrew/issues";

    public SettingsSheetView(OrchestratorStore store) : base(store)
    {
        _memoryEditor = new PlaceholderTextBox("", multiline: true) { Height = 170 };
        _memoryEditor.Editor!.TextChanged += (_, _) => _memoryText = _memoryEditor.Editor!.Text;

        _tabRows = ViewKit.Column(4);
        _headerTitle = new TextBlock
        {
            FontSize = 15,
            FontWeight = FontWeights.SemiBold,
            Foreground = ViewKit.Brush("TextPrimaryBrush")
        };
        _detailHost = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
        _root = BuildRoot();
        Content = _root;

        // `.onAppear` — memory and skills load off the main thread, like `loadMemoryAndSkillsAsync`.
        _ = LoadMemoryAndSkillsAsync();
    }

    /// Preview support: renders a specific tab without user interaction.
    public void ShowTab(SettingsTab tab)
    {
        _selectedTab = tab;
        Update();
    }

    protected override void Update()
    {
        RefreshSidebar();
        _headerTitle.Text = _selectedTab.Title();
        _detailHost.Content = _selectedTab switch
        {
            SettingsTab.General => GeneralTab(),
            SettingsTab.Agents => AgentsTab(),
            SettingsTab.MemoryAndSkills => MemoryAndSkillsTab(),
            SettingsTab.Storage => StorageTab(),
            SettingsTab.Feedback => FeedbackTab(),
            _ => AboutTab()
        };
    }

    // MARK: - Shell (sidebar + detail pane)

    private Grid BuildRoot()
    {
        var sidebar = new Border
        {
            Width = 184,
            Background = ViewKit.Brush("SidebarTintBrush"),
            Child = new Grid()
        };
        var sidebarLayout = (Grid)sidebar.Child;
        sidebarLayout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        sidebarLayout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        sidebarLayout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var title = new TextBlock
        {
            Text = "设置",
            FontSize = 16,
            FontWeight = FontWeights.SemiBold,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            Margin = new Thickness(22, 18, 0, 10)
        };
        Grid.SetRow(title, 0);
        sidebarLayout.Children.Add(title);

        Grid.SetRow(_tabRows, 1);
        _tabRows.Margin = new Thickness(10, 0, 10, 0);
        sidebarLayout.Children.Add(_tabRows);

        var version = ViewKit.Caption($"v{AppVersion}", 10.5, FontWeights.Normal, "TextTertiaryBrush",
            monospacedDigits: true);
        version.Margin = new Thickness(22, 0, 0, 14);
        version.VerticalAlignment = VerticalAlignment.Bottom;
        Grid.SetRow(version, 2);
        sidebarLayout.Children.Add(version);

        var detail = new Grid { Background = ViewKit.Brush("DetailCanvasBackgroundBrush") };
        detail.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        detail.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        detail.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        var header = ViewKit.Row(8);
        header.Margin = new Thickness(22, 18, 22, 12);
        header.Children.Add(_headerTitle);
        header.Children.Add(ViewKit.Spacer());
        var close = SheetControls.RoundCloseButton(Close);
        header.Children.Add(close);
        Grid.SetRow(header, 0);
        detail.Children.Add(header);

        var hairline = new System.Windows.Shapes.Rectangle
        {
            Height = 0.5,
            Fill = ViewKit.Brush("HairlineSubtleBrush"),
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        Grid.SetRow(hairline, 1);
        detail.Children.Add(hairline);

        Grid.SetRow(_detailHost, 2);
        detail.Children.Add(_detailHost);

        var root = new Grid { Width = 720, Height = 510 };
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Grid.SetColumn(sidebar, 0);
        Grid.SetColumn(detail, 1);
        root.Children.Add(sidebar);
        root.Children.Add(detail);
        return root;
    }

    private void RefreshSidebar()
    {
        _tabRows.Children.Clear();
        foreach (SettingsTab tab in Enum.GetValues<SettingsTab>())
        {
            var isSelected = _selectedTab == tab;
            var row = ViewKit.Row(9);
            var icon = Icons.Element(tab.IconName(), 13, ViewKit.Brush(isSelected ? "AppleBlueBrush" : "TextSecondaryBrush"));
            icon.FontWeight = FontWeights.Medium;
            var iconFrame = new Border { Width = 18, Child = icon };
            row.Children.Add(iconFrame);
            row.Children.Add(new TextBlock
            {
                Text = tab.Title(),
                FontSize = 12.5,
                FontWeight = isSelected ? FontWeights.SemiBold : FontWeights.Regular,
                Foreground = ViewKit.Brush(isSelected ? "TextPrimaryBrush" : "TextSecondaryBrush"),
                VerticalAlignment = VerticalAlignment.Center
            });
            row.Children.Add(ViewKit.Spacer());

            var cell = new Border
            {
                CornerRadius = new CornerRadius(9),
                Padding = new Thickness(10, 8, 10, 8),
                Cursor = Input.Cursors.Hand,
                Background = isSelected ? ViewKit.Brush("SidebarRowSelectedFillBrush") : null,
                Child = row
            };
            var captured = tab;
            cell.MouseLeftButtonUp += (_, _) =>
            {
                if (_selectedTab == captured) return;
                _selectedTab = captured;
                Update();
            };
            _tabRows.Children.Add(cell);
        }
    }

    private void Close() => Window.GetWindow(this)?.Close();

    /// Opens a nested modal sheet (`new SheetWindow(...)` + `ShowDialog()`).
    private void OpenNestedSheet(UIElement sheet)
    {
        var owner = Window.GetWindow(this);
        var window = new SheetWindow(sheet);
        if (owner is not null) window.Owner = owner;
        window.ShowDialog();
    }

    // MARK: - 1. 通用

    private FrameworkElement GeneralTab()
    {
        var metrics = Store.CurrentRoomContextMetrics;

        var appearance = new SegmentedPicker(
            AppAppearanceMode.System.DisplayName(),
            AppAppearanceMode.Light.DisplayName(),
            AppAppearanceMode.Dark.DisplayName())
        {
            SelectedIndex = (int)App.LoadAppearance()
        };
        appearance.SelectedIndexChanged += index =>
        {
            var mode = (AppAppearanceMode)index;
            App.SaveAppearance(mode);
            mode.Apply();
            // The brushes swap on appearance changes; rebuilt views pick the new ones up.
            Update();
        };
        var appearanceSection = SheetControls.Section("外观",
            SheetControls.FormRow(ViewKit.Row(8).With(
                new TextBlock
                {
                    Text = "主题模式",
                    FontSize = 13,
                    Foreground = ViewKit.Brush("TextPrimaryBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                },
                ViewKit.Spacer(),
                appearance.Container)));

        // `Section("新建任务默认班底")`
        var crewRows = new List<FrameworkElement>
        {
            SheetControls.FormRow(new TextBlock
            {
                Text = "点击左侧「新任务」时，会自动把勾选的成员拉进新群（随时也可在顶栏增减）：",
                FontSize = 11.5,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                TextWrapping = TextWrapping.Wrap
            })
        };
        var enabledAgents = Store.Agents.Where(agent => agent.IsEnabled).ToList();
        var primaryAgents = enabledAgents.Where(agent => !agent.IsFreePoolAgent).ToList();
        var freeAgents = enabledAgents.Where(agent => agent.IsFreePoolAgent).ToList();
        var defaultFreeCount = freeAgents.Count(agent => Store.DefaultCrewIds.Contains(agent.Id));
        foreach (var agent in primaryAgents) crewRows.Add(DefaultCrewRow(agent));

        if (freeAgents.Count > 0)
        {
            var chevron = Icons.Element("chevron.right", 9.5, ViewKit.Brush("TextTertiaryBrush"));
            chevron.FontWeight = FontWeights.SemiBold;
            if (_showFreeDefaultCrew)
            {
                chevron.LayoutTransform = new RotateTransform(90);
            }
            var freeHeader = ViewKit.Row(7);
            freeHeader.Children.Add(new Border { Width = 12, Child = chevron });
            freeHeader.Children.Add(new TextBlock
            {
                Text = $"免费模型成员（{freeAgents.Count}）",
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                VerticalAlignment = VerticalAlignment.Center
            });
            if (defaultFreeCount > 0)
            {
                freeHeader.Children.Add(new TextBlock
                {
                    Text = $"已默认拉入 {defaultFreeCount} 位",
                    FontSize = 10.5,
                    Foreground = ViewKit.Brush("AppleBlueBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
            freeHeader.Children.Add(ViewKit.Spacer());
            freeHeader.Children.Add(new TextBlock
            {
                Text = _showFreeDefaultCrew ? "收起" : "展开",
                FontSize = 10.5,
                Foreground = ViewKit.Brush("TextTertiaryBrush"),
                VerticalAlignment = VerticalAlignment.Center
            });
            var freeHeaderCell = new Border
            {
                Padding = new Thickness(14, 3, 14, 3),
                Cursor = Input.Cursors.Hand,
                Child = freeHeader
            };
            freeHeaderCell.MouseLeftButtonUp += (_, _) =>
            {
                _showFreeDefaultCrew = !_showFreeDefaultCrew;
                Update();
            };
            crewRows.Add(SheetControls.FormRow(freeHeaderCell, 3));

            if (_showFreeDefaultCrew)
            {
                foreach (var agent in freeAgents)
                {
                    var row = DefaultCrewRow(agent);
                    row.Margin = new Thickness(14, 0, 0, 0);
                    crewRows.Add(row);
                }
            }
        }
        var crewSection = SheetControls.Section("新建任务默认班底", [.. crewRows]);

        // `Section("群聊协作")`
        var hopsDescription = new TextBlock
        {
            Text = "单次提问后，AI 同事之间通过 [[NEXT]] 自动交接棒的最大连续次数（例如 A → B → C 为 2 跳）。设上限可防互相转派死循环烧额度，到达后自动暂停等你确认继续。",
            FontSize = 11,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            TextWrapping = TextWrapping.Wrap
        };
        var watchdogLabel = ViewKit.Column(2).With(
            new TextBlock
            {
                Text = "夜间 / 长任务定时监工",
                FontSize = 13,
                Foreground = ViewKit.Brush("TextPrimaryBrush")
            },
            new TextBlock
            {
                Text = "默认隐式运行，也可以直接在群里用自然语言触发",
                FontSize = 11,
                Foreground = ViewKit.Brush("TextSecondaryBrush")
            });
        var watchdogButton = ViewKit.TextButton(
            Store.CurrentRoom?.Watchdog?.IsEnabled == true ? "调整设置（运行中）" : "配置监工…",
            12.5, FontWeights.Medium, "TextPrimaryBrush", new Thickness(12, 5, 12, 5));
        watchdogButton.Click += (_, _) => OpenNestedSheet(new WatchdogSetupSheet(Store));
        var collaborationSection = SheetControls.Section("群聊协作",
            SheetControls.FormRow(SheetControls.StepperRow($"自动接力最大跳数：{Store.MaxAutoHops} 跳", Store.MaxAutoHops, 1, 6,
                value =>
                {
                    Store.MaxAutoHops = value;
                    Store.Persist();
                }), 3),
            SheetControls.FormRow(hopsDescription, 2),
            SheetControls.FormRow(ViewKit.Row(10).With(watchdogLabel, ViewKit.Spacer(), watchdogButton), 6));

        // `Section("当前任务上下文")`
        var contextLabel = ViewKit.Column(2).With(
            new TextBlock
            {
                Text = $"当前群估算：约 {metrics.FormattedTokens} tokens · {metrics.ActiveMessageCount} 条有效对话",
                FontSize = 13,
                Foreground = ViewKit.Brush("TextPrimaryBrush")
            },
            new TextBlock
            {
                Text = "超过 12K tokens 或 16 条对话时，输入框上方会自动浮现隐式压缩提示。",
                FontSize = 11,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                TextWrapping = TextWrapping.Wrap
            });
        Button compressButton;
        if (Store.IsCompressingContext)
        {
            // `ProgressView().controlSize(.small)` — a small indeterminate spinner in the row.
            compressButton = ViewKit.TextButton("压缩中…", 12.5, FontWeights.Normal, "TextSecondaryBrush", new Thickness(12, 5, 12, 5));
            compressButton.IsEnabled = false;
        }
        else
        {
            compressButton = ViewKit.TextButton("立即压缩", 12.5, FontWeights.Medium, "TextPrimaryBrush", new Thickness(12, 5, 12, 5));
            compressButton.IsEnabled = metrics.ActiveMessageCount > 0;
            compressButton.Click += (_, _) =>
            {
                Store.CompressCurrentRoomContext();
                Close();
            };
        }
        var contextSection = SheetControls.Section("当前任务上下文",
            SheetControls.FormRow(ViewKit.Row(10).With(contextLabel, ViewKit.Spacer(), compressButton), 6));

        var column = ViewKit.Column(14).With(appearanceSection, crewSection, collaborationSection, contextSection);
        column.Margin = new Thickness(0, 0, 0, 16);
        return new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Padding = new Thickness(20, 16, 20, 0),
            Content = column
        };
    }

    /// `defaultCrewRow(_:)` — a checkbox row toggling the member in the new-task default crew.
    private FrameworkElement DefaultCrewRow(AgentConfig agent)
    {
        var isSelected = Store.DefaultCrewIds.Contains(agent.Id);
        var row = ViewKit.Row(9);
        row.Children.Add(Icons.Element(isSelected ? "checkmark.circle.fill" : "circle", 14,
            ViewKit.Brush(isSelected ? "AppleBlueBrush" : "TextTertiaryBrush")));
        row.Children.Add(new ModelBrandAvatarView(agent, agent.Name, 22));
        row.Children.Add(new TextBlock
        {
            Text = agent.Name,
            FontSize = 13,
            FontWeight = FontWeights.Medium,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        });
        row.Children.Add(new TextBlock
        {
            Text = $"@{agent.Handle}",
            FontSize = 11,
            Foreground = ViewKit.Brush("TextTertiaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        });
        row.Children.Add(ViewKit.Spacer());

        var cell = new Border
        {
            Padding = new Thickness(14, 3, 14, 3),
            Cursor = Input.Cursors.Hand,
            Child = row
        };
        var captured = agent.Id;
        cell.MouseLeftButtonUp += (_, _) => Store.ToggleDefaultCrewMember(captured);
        return cell;
    }

    // MARK: - 2. AI 成员

    private FrameworkElement AgentsTab()
    {
        var header = ViewKit.Row(10);
        header.Margin = new Thickness(20, 16, 20, 0);
        header.Children.Add(new TextBlock
        {
            Text = "管理本机 CLI 与兼容 API 成员，新增后自动出现在顶部总控与 @ 列表。",
            FontSize = 12,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis
        });
        header.Children.Add(ViewKit.Spacer());

        var addAgent = new Border
        {
            CornerRadius = new CornerRadius(14),
            Background = ViewKit.Brush("UserBubbleBlueBrush"),
            Padding = new Thickness(12, 6, 12, 6),
            Cursor = Input.Cursors.Hand,
            Child = ViewKit.Row(5).With(
                Icons.Element("plus", 11, Brushes.White),
                new TextBlock
                {
                    Text = "添加 AI",
                    FontSize = 12,
                    FontWeight = FontWeights.Medium,
                    Foreground = Brushes.White,
                    VerticalAlignment = VerticalAlignment.Center
                })
        };
        addAgent.MouseLeftButtonUp += (_, _) => OpenNestedSheet(new AgentEditorSheet(Store, null));
        header.Children.Add(addAgent);

        var cards = ViewKit.Column(10);
        var primaryAgents = Store.Agents.Where(agent => !agent.IsFreePoolAgent).ToList();
        var freeAgents = Store.Agents.Where(agent => agent.IsFreePoolAgent).ToList();
        foreach (var agent in primaryAgents) cards.Children.Add(SettingsAgentCard(agent));

        if (freeAgents.Count > 0)
        {
            var chevron = Icons.Element("chevron.right", 10, ViewKit.Brush("TextTertiaryBrush"));
            chevron.FontWeight = FontWeights.SemiBold;
            if (_showFreeAgentsSection) chevron.LayoutTransform = new RotateTransform(90);

            var badge = new Border
            {
                CornerRadius = new CornerRadius(9),
                Padding = new Thickness(7, 2, 7, 2),
                Background = _showFreeAgentsSection
                    ? ViewKit.Brush("SubtlePillFillBrush")
                    : TintedBrush(ViewKit.Color("AppleGreenBrush"), 0.13),
                Child = new TextBlock
                {
                    Text = _showFreeAgentsSection ? "收起" : "0 费用",
                    FontSize = 10,
                    FontWeight = FontWeights.Medium,
                    Foreground = ViewKit.Brush(_showFreeAgentsSection ? "TextSecondaryBrush" : "AppleGreenBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                }
            };
            var freeHeader = ViewKit.Row(8);
            freeHeader.Children.Add(new Border { Width = 12, Child = chevron });
            freeHeader.Children.Add(new TextBlock
            {
                Text = $"内置免费模型成员（{freeAgents.Count}）",
                FontSize = 12.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = ViewKit.Brush("TextPrimaryBrush"),
                VerticalAlignment = VerticalAlignment.Center
            });
            freeHeader.Children.Add(new TextBlock
            {
                Text = "OpenCode 零费用直连 · 平时折叠按需邀请",
                FontSize = 11,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                VerticalAlignment = VerticalAlignment.Center,
                TextTrimming = TextTrimming.CharacterEllipsis
            });
            freeHeader.Children.Add(ViewKit.Spacer());
            freeHeader.Children.Add(badge);

            var freeHeaderCard = SheetControls.ChatCard(freeHeader, 12, new Thickness(14, 10, 14, 10));
            freeHeaderCard.Cursor = Input.Cursors.Hand;
            freeHeaderCard.MouseLeftButtonUp += (_, _) =>
            {
                _showFreeAgentsSection = !_showFreeAgentsSection;
                Update();
            };
            cards.Children.Add(freeHeaderCard);

            if (_showFreeAgentsSection)
            {
                var freeGroup = ViewKit.Column(8);
                freeGroup.Children.Add(new TextBlock
                {
                    Text = "实时同步自本机 OpenCode 免费池 · 限流与数据政策以官方当时为准，涉密内容请使用主力模型",
                    FontSize = 10.5,
                    Foreground = ViewKit.Brush("TextTertiaryBrush"),
                    TextWrapping = TextWrapping.Wrap,
                    Margin = new Thickness(4, 0, 4, 0)
                });
                foreach (var agent in freeAgents) freeGroup.Children.Add(SettingsAgentCard(agent));
                cards.Children.Add(freeGroup);
            }
        }

        var listScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Padding = new Thickness(20, 16, 20, 18),
            Content = cards
        };
        // A Grid (not a SpacedPanel) so the list gets the remaining height and actually scrolls.
        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        Grid.SetRow(header, 0);
        Grid.SetRow(listScroll, 1);
        root.Children.Add(header);
        root.Children.Add(listScroll);
        return root;
    }

    /// `settingsAgentCard(_:)` — identity row + model/effort pickers + role summary.
    private FrameworkElement SettingsAgentCard(AgentConfig agent)
    {
        var identity = ViewKit.Row(10);
        identity.Children.Add(new ModelBrandAvatarView(agent, agent.Name, 28));

        var badge = new Border
        {
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(6, 1.5, 6, 1.5),
            Background = agent.IsFreePoolAgent
                ? TintedBrush(ViewKit.Color("AppleGreenBrush"), 0.13)
                : ViewKit.Brush("SubtlePillFillBrush"),
            Child = new TextBlock
            {
                Text = agent.IsFreePoolAgent ? "free" : agent.Driver.ShortBadge(),
                FontSize = 10,
                FontFamily = new FontFamily("Consolas"),
                Foreground = ViewKit.Brush(agent.IsFreePoolAgent ? "AppleGreenBrush" : "TextSecondaryBrush"),
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        var nameStack = ViewKit.Row(6);
        nameStack.Children.Add(new TextBlock
        {
            Text = agent.Name,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis
        });
        nameStack.Children.Add(new TextBlock
        {
            Text = $"@{agent.Handle}",
            FontSize = 11,
            Foreground = ViewKit.Brush("TextTertiaryBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis
        });
        nameStack.Children.Add(badge);
        if (!agent.IsEnabled)
        {
            nameStack.Children.Add(new TextBlock
            {
                Text = "已停用",
                FontSize = 10,
                Foreground = ViewKit.Brush("TextTertiaryBrush"),
                VerticalAlignment = VerticalAlignment.Center
            });
        }
        identity.Children.Add(nameStack);
        identity.Children.Add(ViewKit.Spacer());

        if (agent.IsEnabled)
        {
            var isDefault = Store.DefaultCrewIds.Contains(agent.Id);
            var crewPill = new Border
            {
                CornerRadius = new CornerRadius(11),
                Padding = new Thickness(8, 3.5, 8, 3.5),
                Cursor = Input.Cursors.Hand,
                Background = isDefault
                    ? TintedBrush(ViewKit.Color("AppleBlueBrush"), 0.13)
                    : ViewKit.Brush("SubtlePillFillBrush"),
                ToolTip = "切换新建任务群时是否默认拉入该成员",
                Child = new TextBlock
                {
                    Text = isDefault ? "默认入群" : "按需邀请",
                    FontSize = 11,
                    FontWeight = FontWeights.Medium,
                    Foreground = ViewKit.Brush(isDefault ? "AppleBlueBrush" : "TextTertiaryBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                }
            };
            var capturedId = agent.Id;
            crewPill.MouseLeftButtonUp += (_, _) => Store.ToggleDefaultCrewMember(capturedId);
            identity.Children.Add(crewPill);
        }

        var editButton = ViewKit.TextButton("编辑", 11, FontWeights.Normal, "TextPrimaryBrush", new Thickness(9, 3, 9, 3));
        var capturedAgent = agent;
        editButton.Click += (_, _) => OpenNestedSheet(new AgentEditorSheet(Store, capturedAgent));
        identity.Children.Add(editButton);

        // Row 2: the model and reasoning-effort pickers, plus the role summary.
        var pickers = ViewKit.Row(6);
        pickers.Children.Add(SettingsModelPicker(agent));
        var effortPicker = SettingsEffortPicker(agent);
        if (effortPicker is not null) pickers.Children.Add(effortPicker);
        pickers.Children.Add(ViewKit.Spacer());

        var detail = ViewKit.Column(5);
        detail.Children.Add(pickers);
        if (agent.RoleSummary.Trim().Length > 0)
        {
            detail.Children.Add(new TextBlock
            {
                Text = agent.RoleSummary,
                FontSize = 11,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                TextTrimming = TextTrimming.CharacterEllipsis
            });
        }
        detail.Margin = new Thickness(38, 0, 0, 0);

        var card = ViewKit.Column(8).With(identity, detail);
        return SheetControls.ChatCard(card, 12, new Thickness(14, 11, 14, 11));
    }

    /// `settingsModelPickerMenu(for:)` — a locked label or a blue pill menu of model options.
    private FrameworkElement SettingsModelPicker(AgentConfig agent)
    {
        var modelInfo = Store.EffectiveModelDisplay(agent);
        var options = Store.ModelOptions(agent);
        var defaultId = Store.DefaultModelId(agent);
        var isExplicitEmpty = agent.ModelId.Trim().Length == 0;
        var canSwitchModels = agent.Driver is DriverType.AgyCLI or DriverType.CodexCLI || options.Count > 1;

        if (!canSwitchModels)
        {
            return new Border
            {
                CornerRadius = new CornerRadius(5),
                Padding = new Thickness(7, 2.5, 7, 2.5),
                Background = ViewKit.Brush("SubtlePillFillBrush"),
                ToolTip = $"{agent.Name} 已按当前渠道锁定模型，防止误切导致 API 失效",
                Child = new TextBlock
                {
                    Text = modelInfo.ShortLabel,
                    FontSize = 10.5,
                    FontWeight = FontWeights.Medium,
                    Foreground = ViewKit.Brush("TextSecondaryBrush"),
                    MaxWidth = 220,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    VerticalAlignment = VerticalAlignment.Center
                }
            };
        }

        var items = new List<MenuItemRow>
        {
            new()
            {
                Title = defaultId is { Length: > 0 } id ? $"跟随 CLI 默认（{id}）" : "跟随 CLI 默认",
                Checked = isExplicitEmpty,
                Action = () => Store.SwitchAgentModel(agent.Id, "")
            }
        };
        if (options.Count > 0)
        {
            items.Add(MenuItemRow.Divider);
            items.AddRange(options.Select(option => new MenuItemRow
            {
                Title = option.DisplayName,
                Checked = agent.ModelId == option.Id,
                Action = () => Store.SwitchAgentModel(agent.Id, option.Id)
            }));
        }
        items.Add(MenuItemRow.Divider);
        items.Add(new MenuItemRow
        {
            Title = "刷新本机可用模型",
            Action = () => Store.RefreshModelCatalog(agent.Driver, agent.BinaryPath, forceRefresh: true)
        });

        var pill = new Border
        {
            CornerRadius = new CornerRadius(5),
            Padding = new Thickness(7, 2.5, 7, 2.5),
            Background = TintedBrush(ViewKit.Color("AppleBlueBrush"), 0.10),
            Cursor = Input.Cursors.Hand,
            ToolTip = $"点击切换 {agent.Name} 的模型",
            Child = ViewKit.Row(3.5).With(
                new TextBlock
                {
                    Text = modelInfo.ShortLabel,
                    FontSize = 10.5,
                    FontWeight = FontWeights.Medium,
                    Foreground = ViewKit.Brush("AppleBlueBrush"),
                    MaxWidth = 190,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    VerticalAlignment = VerticalAlignment.Center
                },
                Icons.Element("chevron.up.chevron.down", 8, TintedBrush(ViewKit.Color("AppleBlueBrush"), 0.7)))
        };
        var captured = agent;
        pill.MouseLeftButtonUp += (_, _) => MenuPopover.Show(pill, items);
        return pill;
    }

    /// `settingsEffortPickerMenu(for:)` — the reasoning-effort pill; null when the model has none.
    private FrameworkElement? SettingsEffortPicker(AgentConfig agent)
    {
        var levels = Store.SupportedReasoningEfforts(agent.Driver, agent.ModelId);
        if (levels.Count == 0) return null;
        var effortInfo = Store.EffectiveReasoningEffortDisplay(agent);
        var isExplicitEmpty = (agent.ReasoningEffort ?? "").Trim().Length == 0;

        var defLabel = effortInfo.IsDefault && effortInfo.RawLevel.Length > 0
            ? $"跟随默认（{ModelCatalogService.EffortDisplayName(effortInfo.RawLevel)}）"
            : "跟随 CLI 默认";
        var items = new List<MenuItemRow>
        {
            new()
            {
                Title = defLabel,
                Checked = isExplicitEmpty,
                Action = () => Store.SwitchAgentReasoningEffort(agent.Id, "")
            },
            MenuItemRow.Divider
        };
        items.AddRange(levels.Select(level => new MenuItemRow
        {
            Title = ModelCatalogService.EffortDisplayName(level),
            Checked = agent.ReasoningEffort == level,
            Action = () => Store.SwitchAgentReasoningEffort(agent.Id, level)
        }));

        var pill = new Border
        {
            CornerRadius = new CornerRadius(5),
            Padding = new Thickness(6, 1.5, 6, 1.5),
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            Cursor = Input.Cursors.Hand,
            ToolTip = $"点击切换 {agent.Name} 思考深度（当前：{effortInfo.ShortLabel}）",
            Child = ViewKit.Row(3).With(
                Icons.Element("brain", 8.5, ViewKit.Brush("TextSecondaryBrush")),
                new TextBlock
                {
                    Text = effortInfo.ShortLabel.Replace(" (默认)", ""),
                    FontSize = 10.5,
                    FontWeight = FontWeights.Medium,
                    Foreground = ViewKit.Brush("TextSecondaryBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                },
                Icons.Element("chevron.up.chevron.down", 7.5, ViewKit.Brush("TextTertiaryBrush")))
        };
        var captured = agent;
        pill.MouseLeftButtonUp += (_, _) => MenuPopover.Show(pill, items);
        return pill;
    }

    // MARK: - 3. 记忆与 Skill

    private FrameworkElement MemoryAndSkillsTab()
    {
        var memoryHeader = ViewKit.Row(8);
        memoryHeader.Children.Add(new TextBlock
        {
            Text = "全局长期记忆 (MEMORY.md)",
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        });
        memoryHeader.Children.Add(ViewKit.Spacer());
        var saveButton = new Border
        {
            CornerRadius = new CornerRadius(12),
            Background = ViewKit.Brush("UserBubbleBlueBrush"),
            Padding = new Thickness(11, 5, 11, 5),
            Cursor = Input.Cursors.Hand,
            Child = new TextBlock
            {
                Text = "保存并同步全员",
                FontSize = 11.5,
                FontWeight = FontWeights.Medium,
                Foreground = Brushes.White,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        saveButton.MouseLeftButtonUp += (_, _) => Store.SaveGlobalMemoryAndSync(_memoryText);
        memoryHeader.Children.Add(saveButton);

        var memoryGroup = ViewKit.Column(6).With(memoryHeader, SheetControls.ChatCard(_memoryEditor, 10, new Thickness(8)));

        var skillsHeader = ViewKit.Row(8);
        skillsHeader.Children.Add(new TextBlock
        {
            Text = $"共享 Skill 库（{_skillNames.Count} 个）",
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        });
        skillsHeader.Children.Add(ViewKit.Spacer());
        var refreshButton = ViewKit.TextButton("刷新", 11.5, FontWeights.Normal, "TextSecondaryBrush", new Thickness(6, 3, 6, 3));
        refreshButton.Click += (_, _) => _ = RefreshSkillsAsync();
        skillsHeader.Children.Add(refreshButton);
        var openFolderButton = ViewKit.TextButton("打开目录", 11.5, FontWeights.Normal, "TextPrimaryBrush", new Thickness(9, 3, 9, 3));
        openFolderButton.Click += (_, _) => Store.OpenSharedSkillsFolder();
        skillsHeader.Children.Add(openFolderButton);

        FrameworkElement skillsContent;
        if (_skillNames.Count == 0)
        {
            skillsContent = SheetControls.ChatCard(new TextBlock
            {
                Text = $"将任意包含 SKILL.md 的技能目录放入 {DisplayPath(Store.Workspace.SharedSkillsURL)}，所有任务中的 agy、codex、opencode 将自动共享生效。",
                FontSize = 11.5,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                TextWrapping = TextWrapping.Wrap
            }, 10, new Thickness(12));
        }
        else
        {
            var rows = ViewKit.Column(4);
            foreach (var skill in _skillNames)
            {
                var row = ViewKit.Row(8);
                row.Children.Add(Icons.Element("sparkles", 11, ViewKit.Brush("AppleBlueBrush")));
                row.Children.Add(new TextBlock
                {
                    Text = skill,
                    FontSize = 12.5,
                    FontWeight = FontWeights.Medium,
                    Foreground = ViewKit.Brush("TextPrimaryBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                });
                row.Children.Add(ViewKit.Spacer());
                row.Children.Add(new TextBlock
                {
                    Text = "全员已挂载",
                    FontSize = 10.5,
                    Foreground = ViewKit.Brush("AppleGreenBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                });
                rows.Children.Add(new Border { Padding = new Thickness(10, 6, 10, 6), Child = row });
            }
            skillsContent = SheetControls.ChatCard(new ScrollViewer
            {
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                MaxHeight = 120,
                Content = rows
            }, 10);
        }

        var skillsGroup = ViewKit.Column(8).With(skillsHeader, skillsContent);

        var column = ViewKit.Column(14).With(memoryGroup, skillsGroup, ViewKit.Spacer());
        column.VerticalAlignment = VerticalAlignment.Stretch;
        return new Border { Padding = new Thickness(20), Child = column };
    }

    // MARK: - 4. 存储与数据

    private FrameworkElement StorageTab()
    {
        var rootValue = SheetControls.MonoText(DisplayPath(Store.Workspace.RootURL) + System.IO.Path.DirectorySeparatorChar, 12, "TextSecondaryBrush");
        var roomCount = new TextBlock
        {
            Text = $"{Store.Rooms.Count} 个独立子目录",
            FontSize = 13,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        };
        var skillCount = new TextBlock
        {
            Text = $"{_skillNames.Count} 个",
            FontSize = 13,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        };

        var openRoot = ViewKit.TextButton("打开总工作区目录", 12.5, FontWeights.Normal, "TextPrimaryBrush", new Thickness(12, 5, 12, 5));
        openRoot.Click += (_, _) => Store.OpenWorkspaceRootFolder();
        var openRoom = ViewKit.TextButton("打开当前任务目录", 12.5, FontWeights.Normal, "TextPrimaryBrush", new Thickness(12, 5, 12, 5));
        openRoom.Click += (_, _) => Store.OpenCurrentRoomFolder();

        var section = SheetControls.Section("本地优先工作区",
            SheetControls.FormRow(SheetControls.LabelWithValue("总数据目录", rootValue), 7),
            SheetControls.FormRow(SheetControls.LabelWithValue("任务群总数", roomCount), 7),
            SheetControls.FormRow(SheetControls.LabelWithValue("共享 Skill 数量", skillCount), 7),
            SheetControls.FormRow(ViewKit.Row(8).With(openRoot, openRoom), 8));

        var column = ViewKit.Column(14).With(section, ViewKit.Spacer());
        column.Margin = new Thickness(0, 0, 0, 16);
        return new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Padding = new Thickness(20, 16, 20, 0),
            Content = column
        };
    }

    // MARK: - 5. Bug 反馈

    private FrameworkElement FeedbackTab()
    {
        // Header card: troubleshooting copy + GitHub Issues capsule.
        var headerText = ViewKit.Column(3).With(
            new TextBlock
            {
                Text = "问题排查与使用反馈",
                FontSize = 14,
                FontWeight = FontWeights.SemiBold,
                Foreground = ViewKit.Brush("TextPrimaryBrush")
            },
            new TextBlock
            {
                Text = "遇到报错、卡顿或有新点子，欢迎扫码进群直接反馈，或在 GitHub 提交 Issue。",
                FontSize = 11.5,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                TextWrapping = TextWrapping.Wrap,
                MaxWidth = 300
            });
        var githubButton = new Border
        {
            CornerRadius = new CornerRadius(13),
            Padding = new Thickness(10, 6, 10, 6),
            Background = TintedBrush(ViewKit.Color("AppleBlueBrush"), 0.11),
            Cursor = Input.Cursors.Hand,
            VerticalAlignment = VerticalAlignment.Center,
            Child = ViewKit.Row(4).With(
                Icons.Element("arrow.up.right.square", 11, ViewKit.Brush("AppleBlueBrush")),
                new TextBlock
                {
                    Text = "GitHub Issues",
                    FontSize = 11.5,
                    FontWeight = FontWeights.Medium,
                    Foreground = ViewKit.Brush("AppleBlueBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                })
        };
        githubButton.MouseLeftButtonUp += (_, _) => OpenURL(GitHubIssuesURL);

        var headerCard = SheetControls.ChatCard(
            ViewKit.Row(12).With(headerText, ViewKit.Spacer(), githubButton),
            12, new Thickness(14, 12, 14, 12));

        // QQ & WeChat QR cards.
        var blue = ViewKit.Color("AppleBlueBrush");
        var wechatGreen = Color.FromRgb((byte)(0.03 * 255), (byte)(0.68 * 255), (byte)(0.35 * 255));
        var qrCards = ViewKit.Row(14).With(
            FeedbackQRCard("qr_qq", "QQ 反馈群", blue, "person.2.fill",
                "QQ 扫码进入 CrackCrew 反馈群", QQGroupNumber, $"群号 {QQGroupNumber}"),
            FeedbackQRCard("qr_wechat", "微信反馈群", wechatGreen, "message.fill",
                "微信扫码进入 CrackCrew 反馈群", null, "微信扫码进群"));

        // One-click environment info copy.
        var envText = new TextBlock
        {
            Text = $"反馈时附带版本与系统信息（v{AppVersion} · Build {AppBuild}）可帮助更快复现定位。",
            FontSize = 11,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            TextWrapping = TextWrapping.Wrap,
            VerticalAlignment = VerticalAlignment.Center,
            MaxWidth = 260
        };
        var copyEnvButton = new Border
        {
            CornerRadius = new CornerRadius(11),
            Padding = new Thickness(9, 5, 9, 5),
            Cursor = Input.Cursors.Hand,
            Background = _copiedEnvInfo
                ? TintedBrush(ViewKit.Color("AppleGreenBrush"), 0.12)
                : ViewKit.Brush("SubtlePillFillBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            Child = ViewKit.Row(4).With(
                Icons.Element(_copiedEnvInfo ? "checkmark" : "doc.on.doc", 10, ViewKit.Brush(_copiedEnvInfo ? "AppleGreenBrush" : "TextPrimaryBrush")),
                new TextBlock
                {
                    Text = _copiedEnvInfo ? "已复制" : "复制环境信息",
                    FontSize = 11,
                    FontWeight = FontWeights.Medium,
                    Foreground = ViewKit.Brush(_copiedEnvInfo ? "AppleGreenBrush" : "TextPrimaryBrush"),
                    VerticalAlignment = VerticalAlignment.Center
                })
        };
        copyEnvButton.MouseLeftButtonUp += (_, _) => CopyEnvironmentInfo();
        var envCard = SheetControls.ChatCard(
            ViewKit.Row(10).With(
                Icons.Element("info.circle", 12, ViewKit.Brush("TextTertiaryBrush")),
                envText,
                ViewKit.Spacer(),
                copyEnvButton),
            11, new Thickness(12, 9, 12, 9));

        var column = ViewKit.Column(16).With(headerCard, qrCards, envCard);
        column.MaxWidth = 472;
        column.HorizontalAlignment = HorizontalAlignment.Center;
        return new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Padding = new Thickness(22, 16, 22, 16),
            Content = column
        };
    }

    /// `feedbackQRCard(id:title:accent:badgeSymbol:hint:copyableText:copyLabel:)`.
    private FrameworkElement FeedbackQRCard(string id, string title, Color accent, string badgeSymbol,
        string hint, string? copyableText, string copyLabel)
    {
        var qrImage = CommunityQR.Load(id);
        FrameworkElement qrContent;
        if (qrImage is not null)
        {
            qrContent = new Border
            {
                CornerRadius = new CornerRadius(12),
                ClipToBounds = true,
                Margin = new Thickness(6),
                Child = new Image { Source = qrImage, Stretch = Stretch.Uniform, MaxWidth = 132, MaxHeight = 132 }
            };
        }
        else
        {
            var placeholder = Icons.Element("qrcode", 46, TintedBrush(accent, 0.6));
            placeholder.FontWeight = FontWeights.Light;
            qrContent = placeholder;
        }

        var qrArea = new Border
        {
            Width = 144,
            Height = 144,
            CornerRadius = new CornerRadius(14),
            Background = Brushes.White,
            BorderBrush = TintedBrush(accent, 0.22),
            BorderThickness = new Thickness(1),
            Cursor = Input.Cursors.Hand,
            ToolTip = $"点击放大 {title} 二维码",
            Effect = new System.Windows.Media.Effects.DropShadowEffect
            {
                BlurRadius = 10,
                ShadowDepth = 4,
                Opacity = ViewKit.IsDark ? 0.24 : 0.12,
                Color = accent
            },
            Child = qrContent
        };
        var capturedId = id;
        qrArea.MouseLeftButtonUp += (_, _) => ShowZoomedQR(capturedId, title, accent, badgeSymbol, hint, copyableText);

        var titleRow = ViewKit.Row(5);
        titleRow.HorizontalAlignment = HorizontalAlignment.Center;
        titleRow.Children.Add(new System.Windows.Shapes.Ellipse
        {
            Width = 6.5,
            Height = 6.5,
            Fill = new SolidColorBrush(accent),
            VerticalAlignment = VerticalAlignment.Center
        });
        titleRow.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        });

        FrameworkElement action;
        if (copyableText is { } copyText)
        {
            action = new Border
            {
                CornerRadius = new CornerRadius(11),
                Padding = new Thickness(9, 3.5, 9, 3.5),
                Cursor = Input.Cursors.Hand,
                HorizontalAlignment = HorizontalAlignment.Center,
                Background = TintedBrush(_copiedQQGroupNumber ? ViewKit.Color("AppleGreenBrush") : accent, 0.10),
                ToolTip = $"点击复制 QQ 群号 {copyText}",
                Child = ViewKit.Row(4).With(
                    Icons.Element(_copiedQQGroupNumber ? "checkmark" : "doc.on.doc", 9.5, ViewKit.Brush(_copiedQQGroupNumber ? "AppleGreenBrush" : "TextPrimaryBrush")),
                    new TextBlock
                    {
                        Text = _copiedQQGroupNumber ? "已复制群号" : copyLabel,
                        FontSize = 10.5,
                        FontWeight = FontWeights.Medium,
                        Foreground = new SolidColorBrush(_copiedQQGroupNumber ? ViewKit.Color("AppleGreenBrush") : accent),
                        VerticalAlignment = VerticalAlignment.Center
                    })
            };
            action.MouseLeftButtonUp += (_, _) => CopyQQGroupNumber(copyText);
        }
        else
        {
            action = new Border
            {
                CornerRadius = new CornerRadius(11),
                Padding = new Thickness(9, 3.5, 9, 3.5),
                HorizontalAlignment = HorizontalAlignment.Center,
                Background = TintedBrush(accent, 0.10),
                Child = new TextBlock
                {
                    Text = copyLabel,
                    FontSize = 10.5,
                    FontWeight = FontWeights.Medium,
                    Foreground = new SolidColorBrush(accent),
                    VerticalAlignment = VerticalAlignment.Center
                }
            };
        }

        var cardBody = ViewKit.Column(10).With(qrArea, ViewKit.Column(5).With(titleRow, action));
        var card = SheetControls.ChatCard(cardBody, 14, new Thickness(12, 14, 12, 14));
        card.HorizontalAlignment = HorizontalAlignment.Stretch;
        return card;
    }

    /// The zoomed QR popover (`.popover(isPresented:)` with the 224pt image).
    private void ShowZoomedQR(string id, string title, Color accent, string badgeSymbol, string hint, string? copyableText)
    {
        var content = ViewKit.Column(10);
        content.Children.Add(ViewKit.Row(6).With(
            Icons.Element(badgeSymbol, 12, new SolidColorBrush(accent)),
            new TextBlock
            {
                Text = title,
                FontSize = 13.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = ViewKit.Brush("TextPrimaryBrush"),
                VerticalAlignment = VerticalAlignment.Center
            }));

        var qrImage = CommunityQR.Load(id);
        if (qrImage is not null)
        {
            content.Children.Add(new Border
            {
                Width = 224,
                Height = 224,
                CornerRadius = new CornerRadius(16),
                Background = Brushes.White,
                BorderBrush = TintedBrush(accent, 0.22),
                BorderThickness = new Thickness(1),
                Child = new Border
                {
                    Margin = new Thickness(6),
                    ClipToBounds = true,
                    Child = new Image { Source = qrImage, Stretch = Stretch.Uniform }
                }
            });
        }

        content.Children.Add(new TextBlock
        {
            Text = hint,
            FontSize = 11.5,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            TextAlignment = TextAlignment.Center
        });

        if (copyableText is { } copyText)
        {
            var copyButton = new Border
            {
                CornerRadius = new CornerRadius(13),
                Padding = new Thickness(12, 5, 12, 5),
                Cursor = Input.Cursors.Hand,
                HorizontalAlignment = HorizontalAlignment.Center,
                Background = TintedBrush(_copiedQQGroupNumber ? ViewKit.Color("AppleGreenBrush") : accent, 0.12),
                Child = ViewKit.Row(5).With(
                    Icons.Element(_copiedQQGroupNumber ? "checkmark.circle.fill" : "doc.on.doc", 11, ViewKit.Brush(_copiedQQGroupNumber ? "AppleGreenBrush" : "TextPrimaryBrush")),
                    new TextBlock
                    {
                        Text = _copiedQQGroupNumber ? $"已复制群号 {copyText}" : $"复制群号 {copyText}",
                        FontSize = 11.5,
                        FontWeight = FontWeights.Medium,
                        Foreground = new SolidColorBrush(_copiedQQGroupNumber ? ViewKit.Color("AppleGreenBrush") : accent),
                        VerticalAlignment = VerticalAlignment.Center
                    })
            };
            copyButton.MouseLeftButtonUp += (_, _) => CopyQQGroupNumber(copyText);
            content.Children.Add(copyButton);
        }

        // A placeholder so the popover still opens while the QR image loads.
        if (content.Children.Count == 2)
        {
            var placeholder = Icons.Element("qrcode", 224, TintedBrush(accent, 0.6));
            content.Children.Insert(1, placeholder);
        }

        var host = new Grid { MinWidth = 260 };
        host.Children.Add(content);
        MenuPopoverIsolatedShow(content, host);
    }

    /// Opens the zoom popover anchored to nothing visible here — it centres over the sheet window.
    private void MenuPopoverIsolatedShow(UIElement content, Grid host)
    {
        var owner = Window.GetWindow(this);
        if (owner is null) return;
        var popup = new System.Windows.Controls.Primitives.Popup
        {
            PlacementTarget = owner,
            Placement = System.Windows.Controls.Primitives.PlacementMode.Center,
            StaysOpen = false,
            AllowsTransparency = true,
            PopupAnimation = System.Windows.Controls.Primitives.PopupAnimation.Fade
        };
        popup.Child = Popovers.Surface(host, new Thickness(16));
        popup.IsOpen = true;
    }

    private void CopyQQGroupNumber(string number)
    {
        try { Clipboard.SetText(number); } catch { }
        _copiedQQGroupNumber = true;
        ScheduleCopiedReset(() => _copiedQQGroupNumber = false);
        Update();
    }

    private void CopyEnvironmentInfo()
    {
        // `ProcessInfo.operatingSystemVersionString` → the Windows version string.
        var info = $"CrackCrew v{AppVersion} (Build {AppBuild}) | Windows {Environment.OSVersion.VersionString}";
        try { Clipboard.SetText(info); } catch { }
        _copiedEnvInfo = true;
        ScheduleCopiedReset(() => _copiedEnvInfo = false);
        Update();
    }

    /// `DispatchQueue.main.asyncAfter(deadline: .now() + 1.8)` — the copied badge resets itself.
    private void ScheduleCopiedReset(Action reset)
    {
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1.8) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            reset();
            Update();
        };
        timer.Start();
    }

    private static void OpenURL(string url)
    {
        try { Process.Start(new ProcessStartInfo { FileName = url, UseShellExecute = true }); } catch { }
    }

    // MARK: - 6. 关于

    private FrameworkElement AboutTab()
    {
        var icon = CommunityQR.LoadAppIcon();
        var iconView = new Image { Width = 84, Height = 84, Stretch = Stretch.Uniform };
        if (icon is not null) iconView.Source = icon;
        var iconHost = new Border
        {
            Width = 84,
            Height = 84,
            Effect = new System.Windows.Media.Effects.DropShadowEffect
            {
                BlurRadius = 12,
                ShadowDepth = 6,
                Opacity = 0.35,
                Color = ViewKit.Color("GlassShadowBrush")
            },
            Child = iconView
        };

        var titleBlock = ViewKit.Column(4).With(
            new TextBlock
            {
                Text = "CrackCrew",
                FontSize = 20,
                FontWeight = FontWeights.SemiBold,
                Foreground = ViewKit.Brush("TextPrimaryBrush"),
                TextAlignment = TextAlignment.Center
            },
            new TextBlock
            {
                Text = $"版本 {AppVersion} (Build {AppBuild})",
                FontSize = 12,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                TextAlignment = TextAlignment.Center
            });

        var slogan = new TextBlock
        {
            // The macOS line becomes its Windows counterpart.
            Text = "面向 Windows 的轻量原生多模型 CLI 群聊工作台。\n共享本地文档与长期记忆，零 Electron。",
            FontSize = 12.5,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            TextAlignment = TextAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            LineHeight = 18,
            LineStackingStrategy = LineStackingStrategy.BlockLineHeight,
            Margin = new Thickness(36, 0, 36, 0)
        };

        var infoRows = ViewKit.Column(0);
        infoRows.Children.Add(InfoRow("开源协议", "MIT License"));
        infoRows.Children.Add(new System.Windows.Shapes.Rectangle { Height = 0.6, Fill = ViewKit.Brush("HairlineBrush"), Margin = new Thickness(0, 6, 0, 6) });
        infoRows.Children.Add(InfoRow("底层驱动", "Antigravity · Codex · OpenCode · OpenAI API"));
        infoRows.Children.Add(new System.Windows.Shapes.Rectangle { Height = 0.6, Fill = ViewKit.Brush("HairlineBrush"), Margin = new Thickness(0, 6, 0, 6) });
        infoRows.Children.Add(InfoRow("作者 / 维护", "Cracker & CrackCrew Contributors"));
        var infoCard = SheetControls.ChatCard(infoRows, 12, new Thickness(14));
        infoCard.MaxWidth = 400;
        infoCard.HorizontalAlignment = HorizontalAlignment.Center;

        var column = ViewKit.Column(14);
        column.HorizontalAlignment = HorizontalAlignment.Center;
        column.VerticalAlignment = VerticalAlignment.Center;
        column.Children.Add(iconHost);
        column.Children.Add(titleBlock);
        column.Children.Add(slogan);
        column.Children.Add(infoCard);

        var host = new Grid();
        host.Children.Add(column);
        return host;
    }

    private static FrameworkElement InfoRow(string label, string value)
    {
        var row = ViewKit.Row(8);
        row.Children.Add(new TextBlock
        {
            Text = label,
            FontSize = 12,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        });
        row.Children.Add(ViewKit.Spacer());
        row.Children.Add(new TextBlock
        {
            Text = value,
            FontSize = 12,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        });
        return row;
    }

    // MARK: - Helpers

    /// Memory and skills load off the main thread (`loadMemoryAndSkillsAsync`).
    private async Task LoadMemoryAndSkillsAsync()
    {
        var memory = await Store.Workspace.ReadGlobalMemoryAsync();
        var skills = await Store.Workspace.ListSharedSkillNamesAsync();
        MainActor.Post(() =>
        {
            _memoryText = memory;
            _skillNames = skills;
            if (_memoryEditor.Editor!.Text.Length == 0)
            {
                _memoryEditor.Editor!.Text = memory;
            }
            Update();
        });
    }

    /// `refreshSkillsAsync` — reloads just the shared-skill list.
    private async Task RefreshSkillsAsync()
    {
        var skills = await Store.Workspace.ListSharedSkillNamesAsync();
        MainActor.Post(() =>
        {
            _skillNames = skills;
            Update();
        });
    }

    /// `~/CrackCrew/…` in the macOS copy → the same path rooted at the Windows home.
    private static string DisplayPath(string path)
    {
        var home = CrackCrew.Core.Paths.Home.TrimEnd('\\', '/');
        return path.StartsWith(home, StringComparison.Ordinal) ? "~" + path[home.Length..] : path;
    }

    /// `accent.opacity(x)` — a tinted copy of a theme colour for fills and strokes.
    private static Brush TintedBrush(Color color, double opacity)
        => new SolidColorBrush(color) { Opacity = opacity };

    /// `Bundle.main.infoDictionary?["CFBundleShortVersionString"]` — the assembly version.
    private static string AppVersion
    {
        get
        {
            var version = Assembly.GetEntryAssembly()?.GetName().Version;
            return version is null ? "0.2.0" : $"{version.Major}.{version.Minor}.{version.Build}";
        }
    }

    /// `Bundle.main.infoDictionary?["CFBundleVersion"]` — the assembly build number; the Swift
    /// fallback ("2") applies when the assembly carries no explicit build metadata.
    private static string AppBuild
    {
        get
        {
            var version = Assembly.GetEntryAssembly()?.GetName().Version;
            if (version is null) return "2";
            if (version.Revision > 0) return version.Revision.ToString(System.Globalization.CultureInfo.InvariantCulture);
            if (version.Build > 0) return version.Build.ToString(System.Globalization.CultureInfo.InvariantCulture);
            return "2";
        }
    }
}
