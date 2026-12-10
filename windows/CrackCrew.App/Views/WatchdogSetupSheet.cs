using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using CrackCrew.Core;
using Input = System.Windows.Input;

namespace CrackCrew.App.Views;

/// <summary>
/// SheetsView.swift — `WatchdogSetupSheet`: quick setup of the periodic supervisor for the current
/// room. The pickers are rebuilt in `Update()` (the roster can change while the sheet is open);
/// the goal text field keeps its instance so typing survives store refreshes.
/// </summary>
public sealed class WatchdogSetupSheet : StoreView
{
    private string _targetId = "neon";
    private string _supervisorId = "gpt";
    private int _intervalMinutes = 60;
    private int _maxRestarts = 3;
    private string _goalText = "";
    private bool _localFirst = true;

    private readonly PlaceholderTextBox _goalField = null!;
    private readonly Button _targetMenu = null!;
    private readonly Button _supervisorMenu = null!;
    private readonly Button _intervalMenu = null!;
    private readonly Border _startButton = null!;
    private bool _seeded;

    public WatchdogSetupSheet(OrchestratorStore store) : base(store)
    {
        var header = ViewKit.Row(8);
        var badge = ViewKit.Row(8);
        badge.Children.Add(new System.Windows.Shapes.Ellipse
        {
            Width = 7,
            Height = 7,
            Fill = ViewKit.Brush("AppleOrangeBrush"),
            VerticalAlignment = VerticalAlignment.Center
        });
        badge.Children.Add(new TextBlock
        {
            Text = "定时监工",
            FontSize = 16,
            FontWeight = FontWeights.SemiBold,
            Foreground = ViewKit.Brush("TextPrimaryBrush")
        });
        header.Children.Add(badge);
        header.Children.Add(ViewKit.Spacer());
        var cancel = ViewKit.TextButton("取消", 13, FontWeights.Normal, "TextSecondaryBrush", new Thickness(4, 2, 4, 2));
        cancel.Click += (_, _) => Close();
        header.Children.Add(cancel);

        var description = SheetControls.BodySpaced(
            "开启后将按设定周期让监工以只读模式审阅进度；仅在确认卡死或死循环时保留快照并干净重启。也可以直接在对话中自然表述开启。",
            12, "TextSecondaryBrush", 2.5);

        _targetMenu = PillMenuButton(() => ShowAgentMenu(_targetMenu, id => _targetId = id, id => id == _targetId));
        _supervisorMenu = PillMenuButton(() => ShowAgentMenu(_supervisorMenu, id => _supervisorId = id, id => id == _supervisorId));
        _intervalMenu = PillMenuButton(() => ShowIntervalMenu(_intervalMenu));

        _goalField = new PlaceholderTextBox("任务目标（供监工判断是否偏离）", _goalText, multiline: true)
        {
            MinHeight = 50
        };
        _goalField.Editor!.TextChanged += (_, _) => _goalText = _goalField.Editor!.Text;

        var stepperRow = SheetControls.FormRow(BuildStepper(), 5);
        var form = SheetControls.CardRows(
            SheetControls.FormRow(PickerRow("执行者", _targetMenu), 7),
            SheetControls.FormRow(PickerRow("监工", _supervisorMenu), 7),
            SheetControls.FormRow(PickerRow("巡检间隔", _intervalMenu), 7),
            stepperRow,
            SheetControls.ToggleRow("先检查本机活动，异常时交给模型复核", _localFirst,
                value => _localFirst = value),
            SheetControls.FormRow(_goalField, 8));

        var footer = ViewKit.Row(8);
        footer.Children.Add(new TextBlock
        {
            Text = "已内置防休眠锁 · 夜间请插电不合盖",
            FontSize = 11,
            Foreground = ViewKit.Brush("TextTertiaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        });
        footer.Children.Add(ViewKit.Spacer());
        _startButton = new Border
        {
            CornerRadius = new CornerRadius(14),
            Background = ViewKit.Brush("UserBubbleBlueBrush"),
            Padding = new Thickness(16, 7, 16, 7),
            Cursor = Input.Cursors.Hand,
            Child = new TextBlock
            {
                Text = "启动监工",
                FontSize = 13,
                FontWeight = FontWeights.Medium,
                Foreground = Brushes.White
            }
        };
        _startButton.MouseLeftButtonUp += (_, _) => Start();
        footer.Children.Add(_startButton);

        var root = ViewKit.Column(14).With(header, description, form, footer);

        Content = new Border
        {
            Padding = new Thickness(22),
            Background = ViewKit.Brush("SheetBackgroundBrush"),
            Width = 480,
            Height = 420,
            Child = root
        };

        // `.onAppear` — the existing watchdog configuration, or enabled-agent defaults, seed the sheet.
        SeedFromRoom();
        Update();
    }

    protected override void Update()
    {
        var candidates = Candidates();
        if (candidates.Count > 0)
        {
            if (candidates.All(agent => agent.Id != _targetId)) _targetId = candidates[0].Id;
            if (candidates.All(agent => agent.Id != _supervisorId)) _supervisorId = candidates[Math.Min(1, candidates.Count - 1)].Id;
        }
        _targetMenu.Content = MenuLabel(AgentTitle(_targetId));
        _supervisorMenu.Content = MenuLabel(AgentTitle(_supervisorId));
        _intervalMenu.Content = MenuLabel(IntervalTitle(_intervalMinutes));
        RefreshStartButton();
    }

    private void SeedFromRoom()
    {
        if (_seeded) return;
        _seeded = true;
        if (Store.CurrentRoom?.Watchdog is { } existing)
        {
            _targetId = existing.TargetAgentId;
            _supervisorId = existing.SupervisorAgentId;
            _intervalMinutes = existing.IntervalMinutes;
            _maxRestarts = existing.MaxRestarts;
            _goalText = existing.OriginalGoal;
            _localFirst = existing.LocalFirst ?? false;
        }
        else
        {
            var enabled = Store.Agents.Where(agent => agent.IsEnabled).ToList();
            _targetId = enabled.FirstOrDefault()?.Id ?? "neon";
            _supervisorId = enabled.Skip(1).FirstOrDefault()?.Id ?? "gpt";
            _goalText = Store.CurrentRoom?.Messages.LastOrDefault(message => message.SenderType == MessageSenderType.User)?.Content ?? "";
        }
        _goalField.Text = _goalText;
    }

    private void Start()
    {
        if (_targetId == _supervisorId) return;
        var room = Store.CurrentRoom;
        if (room is null) return;
        var goal = _goalText.Trim().Length == 0
            ? (room.Messages.LastOrDefault(message => message.SenderType == MessageSenderType.User)?.Content ?? room.Title)
            : _goalText;
        Store.StartWatchdog(room.Id, _targetId, _supervisorId, _intervalMinutes, _maxRestarts, goal, _localFirst);
        Close();
    }

    private void RefreshStartButton()
    {
        var same = _targetId == _supervisorId;
        _startButton.Opacity = same ? 0.45 : 1.0;
        _startButton.IsEnabled = !same;
    }

    private void Close() => Window.GetWindow(this)?.Close();

    /// `store.currentRoomMembers` when the room has a roster, else the enabled non-free agents.
    private List<AgentConfig> Candidates()
    {
        var members = Store.CurrentRoomMembers;
        if (members.Count > 0) return members;
        return Store.Agents.Where(agent => agent.IsEnabled && !agent.IsFreePoolAgent).ToList();
    }

    private string AgentTitle(string agentId)
    {
        var agent = Store.Agents.FirstOrDefault(entry => entry.Id == agentId);
        return agent is null ? agentId : $"{agent.Name} (@{agent.Handle})";
    }

    // MARK: - Rows & menus

    private static FrameworkElement PickerRow(string label, FrameworkElement menu)
    {
        var row = ViewKit.Row(8);
        row.Children.Add(new TextBlock
        {
            Text = label,
            FontSize = 13,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        });
        row.Children.Add(ViewKit.Spacer());
        menu.VerticalAlignment = VerticalAlignment.Center;
        row.Children.Add(menu);
        return row;
    }

    private static Button PillMenuButton(Action onClick)
    {
        var button = new Button
        {
            Cursor = Input.Cursors.Hand,
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            VerticalAlignment = VerticalAlignment.Center
        };
        button.Template = PillTemplate();
        button.Click += (_, _) => onClick();
        return button;
    }

    private static ControlTemplate PillTemplate()
    {
        var template = new ControlTemplate(typeof(Button));
        var factory = new FrameworkElementFactory(typeof(Border));
        factory.Name = "Root";
        factory.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        factory.SetValue(Border.BackgroundProperty, new TemplateBindingExtension(Control.BackgroundProperty));
        factory.SetValue(Border.PaddingProperty, new TemplateBindingExtension(Control.PaddingProperty));
        var host = new FrameworkElementFactory(typeof(ContentPresenter));
        host.SetValue(ContentPresenter.HorizontalAlignmentProperty, HorizontalAlignment.Center);
        host.SetValue(ContentPresenter.VerticalAlignmentProperty, VerticalAlignment.Center);
        factory.AppendChild(host);
        template.VisualTree = factory;
        return template;
    }

    private FrameworkElement BuildStepper()
    {
        var caption = new TextBlock
        {
            Text = $"最大自动重启：{_maxRestarts} 次",
            FontSize = 13,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        };
        var row = ViewKit.Row(8);
        row.Children.Add(caption);
        row.Children.Add(ViewKit.Spacer());

        var minus = StepButton("minus", () => { _maxRestarts = Math.Max(1, _maxRestarts - 1); caption.Text = $"最大自动重启：{_maxRestarts} 次"; RefreshStartButton(); });
        var plus = StepButton("plus", () => { _maxRestarts = Math.Min(10, _maxRestarts + 1); caption.Text = $"最大自动重启：{_maxRestarts} 次"; RefreshStartButton(); });
        minus.Opacity = _maxRestarts <= 1 ? 0.35 : 1.0;
        plus.Opacity = _maxRestarts >= 10 ? 0.35 : 1.0;
        row.Children.Add(minus);
        row.Children.Add(plus);
        return row;
    }

    private static FrameworkElement StepButton(string symbol, Action onClick)
    {
        var button = new Button
        {
            Style = ViewKit.Resource<Style>("GhostIconButton"),
            Content = Icons.Element(symbol, 10, ViewKit.Brush("TextSecondaryBrush")),
            Width = 22,
            Height = 22,
            Cursor = Input.Cursors.Hand
        };
        button.Background = ViewKit.Brush("SubtlePillFillBrush");
        button.Click += (_, _) => onClick();
        return button;
    }

    private void ShowAgentMenu(Button anchor, Action<string> pick, Func<string, bool> isChecked)
    {
        var candidates = Candidates();
        MenuPopover.Show(anchor, candidates.Select(agent => new MenuItemRow
        {
            Title = $"{agent.Name} (@{agent.Handle})",
            Checked = isChecked(agent.Id),
            Action = () => { pick(agent.Id); Update(); }
        }).ToList());
    }

    private void ShowIntervalMenu(Button anchor)
    {
        (string Title, int Minutes)[] options =
        [
            ("每 1 分钟（测试）", 1),
            ("每 15 分钟", 15),
            ("每 30 分钟", 30),
            ("每 1 小时（推荐）", 60),
            ("每 2 小时", 120)
        ];
        MenuPopover.Show(anchor, options.Select(option => new MenuItemRow
        {
            Title = option.Title,
            Checked = option.Minutes == _intervalMinutes,
            Action = () => { _intervalMinutes = option.Minutes; Update(); }
        }).ToList());
    }

    private static string IntervalTitle(int minutes) => minutes switch
    {
        1 => "每 1 分钟（测试）",
        15 => "每 15 分钟",
        30 => "每 30 分钟",
        120 => "每 2 小时",
        60 => "每 1 小时（推荐）",
        _ => $"每 {minutes} 分钟"
    };

    /// `Text + chevron.up.chevron.down` — the menu pill content.
    private static SpacedPanel MenuLabel(string text)
    {
        var stack = ViewKit.Row(4);
        stack.Children.Add(new TextBlock
        {
            Text = text,
            FontSize = 12.5,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxWidth = 260
        });
        stack.Children.Add(Icons.Element("chevron.up.chevron.down", 9, ViewKit.Brush("TextTertiaryBrush")));
        return stack;
    }
}
