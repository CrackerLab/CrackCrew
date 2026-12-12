using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// SheetsView.swift — `AgentEditorSheet`: add or edit an AI colleague. The draft lives in local
/// state; the text fields are built once and only the driver-dependent half of the form (quick
/// model menu, reasoning-effort menu, per-driver fields) is refreshed in `Update()`, so typing
/// never loses focus to a store change.
/// </summary>
public sealed class AgentEditorSheet : StoreView
{
    private readonly AgentConfig _draft = null!;
    private readonly bool _isNew;

    private readonly TextBlock _title = null!;
    private readonly PlaceholderTextBox _nameField = null!;
    private readonly PlaceholderTextBox _handleField = null!;
    private readonly PlaceholderTextBox _roleField = null!;
    private readonly Button _accentButton = null!;
    private readonly Button _driverButton = null!;

    private readonly Border _quotaHint = null!;
    private readonly Border _apiHint = null!;
    private readonly Border _quickModelRow = null!;
    private readonly Button _quickModelMenu = null!;
    private readonly PlaceholderTextBox _modelIdField = null!;
    private readonly Border _effortRow = null!;
    private readonly Button _effortMenu = null!;
    private readonly TextBlock _effortLabel = null!;
    private readonly PlaceholderTextBox _apiBaseField = null!;
    private readonly PlaceholderTextBox _apiKeyField = null!;
    private readonly PlaceholderTextBox _customCommandField = null!;
    private readonly PlaceholderTextBox _binaryPathField = null!;
    private readonly Border _apiBaseRow = null!;
    private readonly Border _apiKeyRow = null!;
    private readonly Border _customCommandRow = null!;
    private readonly Border _binaryPathRow = null!;

    private readonly Button _removeButton = null!;
    private readonly Border _saveButton = null!;

    public AgentEditorSheet(OrchestratorStore store, AgentConfig? editing) : base(store)
    {
        if (editing is { } existing)
        {
            _draft = existing;
            _isNew = false;
        }
        else
        {
            _draft = new AgentConfig
            {
                Id = "ai-" + Guid.NewGuid().ToString("N")[..6],
                Name = "",
                Handle = "",
                RoleSummary = "通用分析 · 方案补充",
                Driver = DriverType.OpencodeCLI,
                BinaryPath = "",
                ModelId = "",
                ApiBaseURL = "https://api.minimax.chat/v1",
                ApiKey = "",
                CustomCommandTemplate = "",
                Accent = AgentAccent.Indigo,
                CanBeOrchestrator = true,
                IsEnabled = true
            };
            _isNew = true;
        }

        _title = new TextBlock
        {
            Text = _isNew ? "添加 AI 成员" : "编辑 AI 成员",
            FontSize = 16,
            FontWeight = FontWeights.SemiBold,
            Foreground = ViewKit.Brush("TextPrimaryBrush")
        };

        // `Section("基础信息")` — stable rows; the draft fields are never rebuilt.
        _nameField = new PlaceholderTextBox("显示名称（如 MiniMax / Claude）", _draft.Name);
        _handleField = new PlaceholderTextBox("@代号（英文或拼音，如 minimax）", _draft.Handle);
        _roleField = new PlaceholderTextBox("专长描述（供总控协作参考）", _draft.RoleSummary);
        _nameField.Editor!.TextChanged += (_, _) => { _draft.Name = _nameField.Editor!.Text; RefreshSaveButton(); };
        _handleField.Editor!.TextChanged += (_, _) => _draft.Handle = _handleField.Editor!.Text;
        _roleField.Editor!.TextChanged += (_, _) => _draft.RoleSummary = _roleField.Editor!.Text;

        _accentButton = PillButton(() => ShowAccentMenu(_accentButton));
        RefreshAccentLabel();
        var orchestratorToggle = new ToggleSwitch { IsOn = _draft.CanBeOrchestrator };
        orchestratorToggle.Toggled += value => _draft.CanBeOrchestrator = value;
        var enabledToggle = new ToggleSwitch { IsOn = _draft.IsEnabled };
        enabledToggle.Toggled += value => _draft.IsEnabled = value;

        var basicSection = SheetControls.Section("基础信息",
            SheetControls.FormRow(_nameField),
            SheetControls.FormRow(_handleField),
            SheetControls.FormRow(_roleField),
            SheetControls.FormRow(PickerRow("标识色", _accentButton), 7),
            SheetControls.ToggleRow("允许作为顶栏总控切换", _draft.CanBeOrchestrator,
                value => _draft.CanBeOrchestrator = value),
            SheetControls.ToggleRow("启用该成员", _draft.IsEnabled, value => _draft.IsEnabled = value));

        // `Section("接入方式")` — rows whose visibility and labels follow `draft.driver`.
        _driverButton = PillButton(() => ShowDriverMenu(_driverButton));
        var driverRow = PickerRow("驱动", _driverButton);
        RefreshDriverLabel();

        _quotaHint = HintRow("checkmark.circle.fill", "AppleGreenBrush",
            "原生 CLI 通道，QuotaView 可自动识别实时进度与配额。");
        _apiHint = HintRow("info.circle", "TextSecondaryBrush",
            "直连 API 通道；若希望接入 QuotaView 监控，可选 OpenCode CLI。");

        _quickModelMenu = PillButton(() => ShowQuickModelMenu(_quickModelMenu));
        _quickModelRow = SheetControls.FormRow(PickerRow("快捷选模型", _quickModelMenu), 7);

        _modelIdField = new PlaceholderTextBox(ModelPlaceholder, _draft.ModelId);
        _modelIdField.Editor!.TextChanged += (_, _) => _draft.ModelId = _modelIdField.Editor!.Text;

        _effortMenu = PillButton(() => ShowEffortMenu(_effortMenu));
        var brain = Icons.Element("brain", 10.5, ViewKit.Brush("TextSecondaryBrush"));
        brain.FontWeight = FontWeights.Medium;
        _effortLabel = new TextBlock
        {
            FontSize = 12,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        };
        var effortStack = ViewKit.Row(4).With(brain, _effortLabel,
            Icons.Element("chevron.up.chevron.down", 9, ViewKit.Brush("TextTertiaryBrush")));
        _effortMenu.Content = effortStack;
        _effortRow = SheetControls.FormRow(PickerRow("思考深度", _effortMenu), 7);

        _apiBaseField = new PlaceholderTextBox("API Base URL（如 https://api.deepseek.com/v1）", _draft.ApiBaseURL);
        _apiBaseField.Editor!.TextChanged += (_, _) => _draft.ApiBaseURL = _apiBaseField.Editor!.Text;
        _apiKeyField = new PlaceholderTextBox("API Key（sk-...）", _draft.ApiKey, secure: true);
        _apiKeyField.TextChanged += () => _draft.ApiKey = _apiKeyField.Text;
        _customCommandField = new PlaceholderTextBox("命令模板（使用 {{prompt}} 占位）", _draft.CustomCommandTemplate);
        _customCommandField.Editor!.TextChanged += (_, _) => _draft.CustomCommandTemplate = _customCommandField.Editor!.Text;
        _binaryPathField = new PlaceholderTextBox("自定义 CLI 路径（留空自动探测）", _draft.BinaryPath);
        _binaryPathField.Editor!.TextChanged += (_, _) => _draft.BinaryPath = _binaryPathField.Editor!.Text;
        _apiBaseRow = SheetControls.FormRow(_apiBaseField);
        _apiKeyRow = SheetControls.FormRow(_apiKeyField);
        _customCommandRow = SheetControls.FormRow(_customCommandField);
        _binaryPathRow = SheetControls.FormRow(_binaryPathField);

        var accessSection = SheetControls.Section("接入方式",
            SheetControls.FormRow(driverRow, 7),
            SheetControls.FormRow(_quotaHint, 4),
            SheetControls.FormRow(_apiHint, 4),
            _quickModelRow,
            SheetControls.FormRow(_modelIdField),
            _effortRow,
            _apiBaseRow,
            _apiKeyRow,
            _customCommandRow,
            _binaryPathRow);

        // Footer: `移除成员` (destructive, editing only) — spacer — the blue capsule save button.
        _removeButton = ViewKit.TextButton("移除成员", 13, FontWeights.Normal, "AppleRedBrush", new Thickness(10, 5, 10, 5));
        _removeButton.Click += (_, _) =>
        {
            Store.DeleteAgent(_draft.Id);
            Close();
        };

        _saveButton = new Border
        {
            CornerRadius = new CornerRadius(14),
            Background = ViewKit.Brush("UserBubbleBlueBrush"),
            Padding = new Thickness(18, 7, 18, 7),
            Cursor = Cursors.Hand,
            Child = new TextBlock
            {
                Text = _isNew ? "加入群聊" : "保存",
                FontSize = 13,
                FontWeight = FontWeights.Medium,
                Foreground = Brushes.White
            }
        };
        _saveButton.MouseLeftButtonUp += (_, _) => Save();
        var footer = ViewKit.Row(8);
        if (!_isNew) footer.Children.Add(_removeButton);
        footer.Children.Add(ViewKit.Spacer());
        footer.Children.Add(_saveButton);

        var header = ViewKit.Row(8);
        header.Children.Add(_title);
        header.Children.Add(ViewKit.Spacer());
        var cancel = ViewKit.TextButton("取消", 13, FontWeights.Normal, "TextSecondaryBrush", new Thickness(4, 2, 4, 2));
        cancel.Click += (_, _) => Close();
        header.Children.Add(cancel);

        var formScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = ViewKit.Column(16).With(basicSection, accessSection),
            VerticalAlignment = VerticalAlignment.Stretch
        };

        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Grid.SetRow(header, 0);
        Grid.SetRow(formScroll, 1);
        Grid.SetRow(footer, 2);
        root.Children.Add(header);
        root.Children.Add(formScroll);
        root.Children.Add(footer);

        Content = new Border
        {
            Padding = new Thickness(22),
            Background = ViewKit.Brush("SheetBackgroundBrush"),
            Width = 500,
            Height = 550,
            Child = root
        };

        RefreshSaveButton();
        Update();
        // `.onAppear` — the catalog for the initial driver loads as the sheet opens.
        Store.RefreshModelCatalog(_draft.Driver, _draft.BinaryPath);
    }

    /// <summary>Refreshes the driver-dependent rows; the text fields stay untouched.</summary>
    protected override void Update()
    {
        var monitored = _draft.Driver.IsMonitoredByQuotaView();
        _quotaHint.Visibility = monitored ? Visibility.Visible : Visibility.Collapsed;
        _apiHint.Visibility = _draft.Driver == DriverType.OpenAIAPI ? Visibility.Visible : Visibility.Collapsed;

        var showQuickModel = _draft.Driver != DriverType.CustomCLI;
        _quickModelRow.Visibility = showQuickModel ? Visibility.Visible : Visibility.Collapsed;
        if (showQuickModel) RefreshQuickModelLabel();

        _modelIdField.Placeholder = ModelPlaceholder;

        var supportedEfforts = Store.SupportedReasoningEfforts(_draft.Driver, _draft.ModelId);
        _effortRow.Visibility = supportedEfforts.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (supportedEfforts.Count > 0)
        {
            var current = (_draft.ReasoningEffort ?? "").Trim();
            _effortLabel.Text = current.Length == 0 ? "跟随 CLI 默认" : ModelCatalogService.EffortDisplayName(current);
        }

        var isAPI = _draft.Driver == DriverType.OpenAIAPI;
        var isCustom = _draft.Driver == DriverType.CustomCLI;
        _apiBaseRow.Visibility = isAPI ? Visibility.Visible : Visibility.Collapsed;
        _apiKeyRow.Visibility = isAPI ? Visibility.Visible : Visibility.Collapsed;
        _customCommandRow.Visibility = isCustom ? Visibility.Visible : Visibility.Collapsed;
        _binaryPathRow.Visibility = !isAPI && !isCustom ? Visibility.Visible : Visibility.Collapsed;
    }

    private void Save()
    {
        if (_draft.Name.Trim().Length == 0) return;
        var clean = _draft;
        clean.Name = clean.Name.Trim();
        clean.Handle = clean.Handle.Trim().Replace("@", "").ToLowerInvariant();
        if (clean.Handle.Length == 0)
        {
            clean.Handle = clean.Name.ToLowerInvariant().Replace(" ", "");
        }
        Store.SaveAgent(clean);
        Close();
    }

    /// `.disabled(name.isEmpty) + .opacity(0.45)` — the save capsule greys out without a name.
    private void RefreshSaveButton()
    {
        var empty = _draft.Name.Trim().Length == 0;
        _saveButton.Opacity = empty ? 0.45 : 1.0;
        _saveButton.IsEnabled = !empty;
    }

    private void Close() => Window.GetWindow(this)?.Close();

    private string ModelPlaceholder => _draft.Driver switch
    {
        DriverType.AgyCLI => "模型 ID（如 gemini-4-neon-high，留空用默认）",
        DriverType.CodexCLI => "模型 ID（留空使用 Codex 默认模型）",
        DriverType.OpencodeCLI => "模型 ID（如 deepseek/deepseek-chat，留空用默认）",
        DriverType.CustomCLI => "备注模型名（可选）",
        _ => "Model ID（如 MiniMax-M4 / deepseek-chat）"
    };

    // MARK: - Rows & menus

    /// `标识色` / `驱动` rows: label on the left, the menu pill on the right.
    private static SpacedPanel PickerRow(string label, FrameworkElement menu)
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

    /// `Label("…", systemImage:)` — a hint line with a small leading symbol.
    private static Border HintRow(string symbol, string brushKey, string text)
    {
        var row = ViewKit.Row(6);
        row.Children.Add(Icons.Element(symbol, 11, ViewKit.Brush(brushKey)));
        var block = ViewKit.Body(text, 11.5, FontWeights.Normal, brushKey);
        block.VerticalAlignment = VerticalAlignment.Center;
        row.Children.Add(block);
        return new Border { Child = row };
    }

    /// The rounded quiet pill the menus hang off (`RoundedRectangle(cornerRadius: 6)` fill).
    private static Button PillButton(Action onClick)
    {
        var button = new Button
        {
            Cursor = Cursors.Hand,
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            VerticalAlignment = VerticalAlignment.Center
        };
        button.Template = PlainPillTemplate();
        button.Click += (_, _) => onClick();
        return button;
    }

    private static ControlTemplate PlainPillTemplate()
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

    private void RefreshDriverLabel()
        => _driverButton.Content = MenuLabel(_draft.Driver.DisplayName());

    private void ShowDriverMenu(Button anchor)
    {
        MenuPopover.Show(anchor, Enum.GetValues<DriverType>().Select(driver => new MenuItemRow
        {
            Title = driver.DisplayName(),
            Checked = driver == _draft.Driver,
            Action = () =>
            {
                if (_draft.Driver == driver) return;
                _draft.Driver = driver;
                // `.onChange(of: draft.driver)` — the new driver's catalog loads as it is picked.
                Store.RefreshModelCatalog(driver, _draft.BinaryPath);
                RefreshDriverLabel();
                Update();
            }
        }).ToList());
    }

    private void RefreshAccentLabel()
    {
        var stack = ViewKit.Row(6);
        stack.Children.Add(new System.Windows.Shapes.Ellipse
        {
            Width = 7,
            Height = 7,
            Fill = Icons.AccentBrush(_draft.Accent),
            VerticalAlignment = VerticalAlignment.Center
        });
        stack.Children.Add(new TextBlock
        {
            Text = _draft.Accent.DisplayName(),
            FontSize = 12.5,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(2, 0, 4, 0)
        });
        _accentButton.Padding = new Thickness(9, 4, 9, 4);
        _accentButton.Content = stack;
    }

    private void ShowAccentMenu(Button anchor)
    {
        MenuPopover.Show(anchor, Enum.GetValues<AgentAccent>().Select(accent => new MenuItemRow
        {
            Title = accent.DisplayName(),
            Checked = accent == _draft.Accent,
            Action = () =>
            {
                _draft.Accent = accent;
                RefreshAccentLabel();
            }
        }).ToList());
    }

    private void ShowQuickModelMenu(Button anchor)
    {
        var options = Store.ModelOptions(_draft, allowAllIfUnscoped: _isNew);
        var defaultId = Store.DefaultModelId(_draft);
        var currentId = _draft.ModelId.Trim();

        var items = new List<MenuItemRow>
        {
            new()
            {
                Title = defaultId is { Length: > 0 } id ? $"跟随 CLI 默认（{id}）" : "跟随 CLI 默认",
                Checked = currentId.Length == 0,
                Action = () => { _draft.ModelId = ""; Update(); }
            }
        };

        if (options.Count > 0)
        {
            var regular = options.Where(option => !option.Id.ToLowerInvariant().StartsWith("opencode/", StringComparison.Ordinal)).ToList();
            var free = options.Where(option => option.Id.ToLowerInvariant().StartsWith("opencode/", StringComparison.Ordinal)).ToList();

            if (regular.Count > 0)
            {
                items.Add(MenuItemRow.Divider);
                items.AddRange(regular.Select(option => new MenuItemRow
                {
                    Title = option.DisplayName,
                    Checked = _draft.ModelId == option.Id,
                    Action = () => { _draft.ModelId = option.Id; Update(); }
                }));
            }

            if (free.Count > 0)
            {
                items.Add(MenuItemRow.Divider);
                items.Add(new MenuItemRow
                {
                    Title = $"免费模型（{free.Count}）",
                    SubItems = free.Select(option => new MenuItemRow
                    {
                        Title = option.DisplayName,
                        Checked = _draft.ModelId == option.Id,
                        Action = () => { _draft.ModelId = option.Id; Update(); }
                    }).ToList()
                });
            }
        }

        items.Add(MenuItemRow.Divider);
        items.Add(new MenuItemRow
        {
            Title = "刷新本机可用模型",
            Action = () => Store.RefreshModelCatalog(_draft.Driver, _draft.BinaryPath, forceRefresh: true)
        });

        MenuPopover.Show(anchor, items);
    }

    private void RefreshQuickModelLabel()
    {
        var defaultId = Store.DefaultModelId(_draft);
        var currentId = _draft.ModelId.Trim();
        _quickModelMenu.Content = MenuLabel(
            currentId.Length == 0
                ? defaultId is { Length: > 0 } id ? $"{Store.FriendlyModelLabel(id, _draft.Driver)} (默认)" : "跟随 CLI 默认"
                : Store.FriendlyModelLabel(currentId, _draft.Driver));
    }

    private void ShowEffortMenu(Button anchor)
    {
        var levels = Store.SupportedReasoningEfforts(_draft.Driver, _draft.ModelId);
        var current = (_draft.ReasoningEffort ?? "").Trim();
        var items = new List<MenuItemRow>
        {
            new()
            {
                Title = "跟随 CLI 默认",
                Checked = current.Length == 0,
                Action = () => { _draft.ReasoningEffort = null; Update(); }
            },
            MenuItemRow.Divider
        };
        items.AddRange(levels.Select(level => new MenuItemRow
        {
            Title = ModelCatalogService.EffortDisplayName(level),
            Checked = current == level,
            Action = () => { _draft.ReasoningEffort = level; Update(); }
        }));
        MenuPopover.Show(anchor, items);
    }

    /// `Menu { … } label: { Text + chevron }` — the pill content with a trailing up/down chevron.
    private static SpacedPanel MenuLabel(string text)
    {
        var stack = ViewKit.Row(4);
        stack.Children.Add(new TextBlock
        {
            Text = text,
            FontSize = 12,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxWidth = 300
        });
        stack.Children.Add(Icons.Element("chevron.up.chevron.down", 9, ViewKit.Brush("TextTertiaryBrush")));
        return stack;
    }
}
