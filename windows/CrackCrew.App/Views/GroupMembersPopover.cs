using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// GroupMembersPopover.swift — the room roster with the inline model / thinking-depth switcher pills,
/// the invitable lists (main + free pool) and the add-to-contacts entry.
/// </summary>
public sealed class GroupMembersPopover : StoreView
{
    private readonly Binding<bool> _showFreeInvitableMembers;
    private readonly Action _onAddAgent;
    private readonly Action<AgentConfig> _onEditAgent;
    private readonly SpacedPanel _stack = ViewKit.Column(8);

    public GroupMembersPopover(OrchestratorStore store, Binding<bool> showFreeInvitableMembers,
        Action onAddAgent, Action<AgentConfig> onEditAgent) : base(store)
    {
        _showFreeInvitableMembers = showFreeInvitableMembers;
        _onAddAgent = onAddAgent;
        _onEditAgent = onEditAgent;

        Width = 416;
        _showFreeInvitableMembers.Changed += Update;
        Unloaded += (_, _) => _showFreeInvitableMembers.Changed -= Update;
        Content = new Border { Padding = new Thickness(8), Child = _stack };
    }

    protected override void Update()
    {
        _stack.Children.Clear();
        var room = Store.CurrentRoom;
        var roomCrew = Store.MembersIn(room);
        var invitable = Store.NonMembersIn(room);
        var currentOrchId = Store.ActiveOrchestrator?.Id;

        var header = ViewKit.Row(0);
        header.Children.Add(ViewKit.Caption("本群成员", 12, FontWeights.SemiBold, "TextPrimaryBrush"));
        header.Children.Add(ShellKit.Spacer());
        var refresh = ViewKit.IconButton("arrow.clockwise", "刷新本机 CLI 可用模型清单", 10.5,
            "TextTertiaryBrush", width: 20, height: 20);
        refresh.Click += (_, _) => Store.RefreshModelCatalogsInBackground(forceRefresh: true);
        header.Children.Add(refresh);
        header.Children.Add(ViewKit.Caption($"{roomCrew.Count} 位在群", 10.5, FontWeights.Normal, "TextTertiaryBrush",
            monospacedDigits: true, marginLeft: 2));
        _stack.Children.Add(new Border { Padding = new Thickness(10, 6, 10, 0), Child = header });

        var list = new StackPanel();
        foreach (var member in roomCrew)
        {
            list.Children.Add(MemberRow(member, roomCrew.Count, currentOrchId, room?.Id));
        }

        if (invitable.Count > 0)
        {
            var primaryInvitable = invitable.Where(candidate => !candidate.IsFreePoolAgent).ToList();
            var freeInvitable = invitable.Where(candidate => candidate.IsFreePoolAgent).ToList();

            list.Children.Add(new Separator { Margin = new Thickness(6, 4, 6, 4) });

            if (primaryInvitable.Count > 0)
            {
                var title = ViewKit.Row(0);
                title.Children.Add(ViewKit.Caption("可邀请加入", 11, FontWeights.Medium, "TextSecondaryBrush"));
                title.Children.Add(ShellKit.Spacer());
                list.Children.Add(new Border { Padding = new Thickness(8, 0, 8, 0), Child = title });
                foreach (var candidate in primaryInvitable)
                {
                    list.Children.Add(InvitableRow(candidate, room?.Id));
                }
            }

            if (freeInvitable.Count > 0)
            {
                var expanded = _showFreeInvitableMembers.Value;
                list.Children.Add(FreeSectionHeader(freeInvitable.Count, expanded));

                if (expanded)
                {
                    var freeList = ViewKit.Column(2);
                    freeList.Children.Add(new Border
                    {
                        Padding = new Thickness(8, 3, 8, 3),
                        Child = ViewKit.Body("实时同步自本机 OpenCode 免费池 · 限流与数据政策以官方当时为准，涉密内容请用主力模型",
                            9.5, FontWeights.Normal, "TextTertiaryBrush")
                    });
                    foreach (var candidate in freeInvitable)
                    {
                        freeList.Children.Add(InvitableRow(candidate, room?.Id));
                    }
                    list.Children.Add(freeList);
                }
            }
        }

        _stack.Children.Add(new ScrollViewer
        {
            Content = list,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            MaxHeight = 320
        });

        _stack.Children.Add(new Separator { Margin = new Thickness(6, 0, 6, 0) });

        var add = ViewKit.Row(7);
        var addIcon = ViewKit.Icon("person.badge.plus", 12, "AppleBlueBrush");
        addIcon.FontWeight = FontWeights.Medium;
        add.Children.Add(addIcon);
        add.Children.Add(ViewKit.Caption("新增 AI 成员到通讯录…", 12, FontWeights.Medium, "AppleBlueBrush"));
        add.Children.Add(ShellKit.Spacer());
        var addButton = new Border
        {
            Background = Brushes.Transparent,
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(10, 6, 10, 6),
            Margin = new Thickness(0, 0, 0, 4),
            Cursor = Cursors.Hand,
            Child = add
        };
        addButton.MouseLeftButtonUp += (_, _) => _onAddAgent();
        _stack.Children.Add(addButton);
    }

    // MARK: - Rows

    private FrameworkElement MemberRow(AgentConfig member, int crewCount, string? currentOrchId, Guid? roomId)
    {
        var avatar = new IMessageAvatarCircle(member,
            Store.RuntimeStates.GetValueOrDefault(member.Id)?.IsBusy == true,
            member.Id == currentOrchId, Colors.Transparent, 28);

        var nameRow = ViewKit.Row(5);
        nameRow.Children.Add(ViewKit.Caption(member.Name, 12.5, FontWeights.Medium, "TextPrimaryBrush"));
        if (member.Id == currentOrchId)
        {
            nameRow.Children.Add(Pill("总控", 9.5, FontWeights.Medium, "AppleBlueBrush",
                ViewKit.Color("AppleBlueBrush"), 0.14, new Thickness(5, 1, 5, 1)));
        }

        var modelInfo = Store.EffectiveModelDisplay(member);
        var switchers = ViewKit.Row(5);
        switchers.Children.Add(MemberModelPicker(member, modelInfo.ShortLabel));
        switchers.Children.Add(MemberEffortPicker(member));

        var text = ViewKit.Column(2.5);
        text.Children.Add(nameRow);
        text.Children.Add(switchers);
        var textHost = new Border { Child = text, HorizontalAlignment = HorizontalAlignment.Stretch };

        // `.frame(minWidth: 0, maxWidth: .infinity)` — the text column stretches; the trailing
        // 移出 button keeps its intrinsic size (layoutPriority(2)).
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        avatar.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(avatar, 0);
        grid.Children.Add(avatar);
        Grid.SetColumn(textHost, 1);
        grid.Children.Add(textHost);
        if (crewCount > 1 && roomId is { } id)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var removeButton = BuildRemoveButton(member, id);
            Grid.SetColumn(removeButton, 2);
            grid.Children.Add(removeButton);
        }

        return new Border { Padding = new Thickness(8, 5, 8, 5), Child = grid };
    }

    private FrameworkElement BuildRemoveButton(AgentConfig member, Guid roomId)
    {
        var label = ViewKit.Caption("移出", 10.5, FontWeights.Medium, "TextSecondaryBrush");
        var button = new Border
        {
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(8, 3.5, 8, 3.5),
            Margin = new Thickness(8, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center,
            Cursor = Cursors.Hand,
            Child = label
        };
        button.MouseLeftButtonUp += (_, _) => Store.RemoveMember(member.Id, roomId);
        return button;
    }

    private FrameworkElement InvitableRow(AgentConfig candidate, Guid? roomId)
    {
        var avatar = new IMessageAvatarCircle(candidate, false, false, Colors.Transparent, 26) { Opacity = 0.82 };

        var text = ViewKit.Column(1);
        text.Children.Add(ViewKit.Caption(candidate.Name, 12.5, FontWeights.Medium, "TextPrimaryBrush"));
        text.Children.Add(ViewKit.Caption($"@{candidate.Handle} · {candidate.RoleSummary}", 10, FontWeights.Normal,
            "TextTertiaryBrush"));
        var textHost = new Border { Child = text, HorizontalAlignment = HorizontalAlignment.Stretch };

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        avatar.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(avatar, 0);
        grid.Children.Add(avatar);
        Grid.SetColumn(textHost, 1);
        grid.Children.Add(textHost);

        if (roomId is { } id)
        {
            var label = ViewKit.Caption("拉入群", 11, FontWeights.Medium, "TextPrimaryBrush");
            label.Foreground = Brushes.White;
            var button = new Border
            {
                Background = ViewKit.Brush("UserBubbleBlueBrush"),
                CornerRadius = new CornerRadius(9),
                Padding = new Thickness(9, 4, 9, 4),
                Margin = new Thickness(8, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Cursor = Cursors.Hand,
                Child = label
            };
            button.MouseLeftButtonUp += (_, _) => Store.AddMember(candidate.Id, id);
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Grid.SetColumn(button, 2);
            grid.Children.Add(button);
        }

        return new Border { Padding = new Thickness(8, 4, 8, 4), Child = grid };
    }

    private FrameworkElement FreeSectionHeader(int freeCount, bool expanded)
    {
        var row = ViewKit.Row(6);
        var chevron = ViewKit.Icon("chevron.right", 9, "TextTertiaryBrush");
        chevron.FontWeight = FontWeights.SemiBold;
        chevron.Width = 10;
        chevron.LayoutTransform = new RotateTransform(expanded ? 90 : 0);
        row.Children.Add(chevron);
        row.Children.Add(ViewKit.Caption("免费模型成员", 11, FontWeights.Medium, "TextSecondaryBrush"));
        row.Children.Add(ViewKit.Caption($"({freeCount})", 10.5, FontWeights.Normal, "TextTertiaryBrush",
            monospacedDigits: true));
        row.Children.Add(ShellKit.Spacer());

        if (expanded)
        {
            row.Children.Add(Pill("收起", 9.5, FontWeights.Medium, "TextSecondaryBrush",
                ViewKit.Color("SubtlePillFillBrush"), 1.0, new Thickness(6, 1.5, 6, 1.5)));
        }
        else
        {
            row.Children.Add(Pill("0 费用", 9.5, FontWeights.Medium, "AppleGreenBrush",
                ViewKit.Color("AppleGreenBrush"), 0.12, new Thickness(6, 1.5, 6, 1.5)));
        }

        var header = new Border
        {
            Background = new SolidColorBrush(WithAlpha(ViewKit.Color("SubtlePillFillBrush"), 0.65)),
            CornerRadius = new CornerRadius(7),
            Padding = new Thickness(8, 6, 8, 6),
            Cursor = Cursors.Hand,
            Child = row
        };
        header.MouseLeftButtonUp += (_, _) =>
        {
            var willExpand = !_showFreeInvitableMembers.Value;
            _showFreeInvitableMembers.Value = willExpand;
            if (willExpand)
            {
                _ = Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Background,
                    () => header.BringIntoView());
            }
        };
        return header;
    }

    // MARK: - Model & effort switcher pills

    private FrameworkElement MemberModelPicker(AgentConfig member, string displayLabel)
    {
        var options = Store.ModelOptions(member);
        var defaultId = Store.DefaultModelId(member);
        var isExplicitEmpty = string.IsNullOrWhiteSpace(member.ModelId);
        var canSwitch = member.Driver is DriverType.AgyCLI or DriverType.CodexCLI || options.Count > 1;

        if (!canSwitch)
        {
            var label = ViewKit.Caption(displayLabel, 10.5, FontWeights.Regular, "TextSecondaryBrush");
            label.MaxWidth = 168;
            label.TextTrimming = TextTrimming.CharacterEllipsis;
            var fixedPill = PillBorder(ViewKit.Color("SubtlePillFillBrush"), new Thickness(6, 2, 6, 2));
            fixedPill.Child = label;
            ToolTipService.SetToolTip(fixedPill,
                $"{member.Name} 当前固定使用 {displayLabel}（已锁定同通道防误切；如需更换请在成员编辑中修改）");
            return fixedPill;
        }

        var row = ViewKit.Row(4);
        var text = ViewKit.Caption(displayLabel, 10.5, FontWeights.Regular, "TextSecondaryBrush");
        text.MaxWidth = 158;
        text.TextTrimming = TextTrimming.CharacterEllipsis;
        row.Children.Add(text);
        var chevron = ViewKit.Icon("chevron.up.chevron.down", 8, "TextTertiaryBrush");
        chevron.FontWeight = FontWeights.SemiBold;
        row.Children.Add(chevron);
        var pill = PillBorder(ViewKit.Color("SubtlePillFillBrush"), new Thickness(6, 2, 6, 2));
        pill.Child = row;
        ToolTipService.SetToolTip(pill, $"点击切换 {member.Name} 当前使用的模型（{member.Driver.ShortBadge()}）");

        var menu = new ContextMenu { Placement = PlacementMode.Bottom };
        var defaultTitle = defaultId is { } id ? $"跟随 CLI 默认（{id}）" : "跟随 CLI 默认";
        menu.Items.Add(MenuItemChecked(defaultTitle, isExplicitEmpty, () => Store.SwitchAgentModel(member.Id, "")));
        if (options.Count > 0)
        {
            menu.Items.Add(new Separator());
            foreach (var option in options)
            {
                var chosen = member.ModelId == option.Id;
                menu.Items.Add(MenuItemChecked(option.DisplayName, chosen,
                    () => Store.SwitchAgentModel(member.Id, option.Id)));
            }
        }
        menu.Items.Add(new Separator());
        var refreshItem = new MenuItem { Header = "刷新可用模型列表" };
        refreshItem.Click += (_, _) =>
            Store.RefreshModelCatalog(member.Driver, binaryOverride: member.BinaryPath, forceRefresh: true);
        menu.Items.Add(refreshItem);
        var customItem = new MenuItem { Header = "自定义模型 ID…" };
        customItem.Click += (_, _) => _onEditAgent(member);
        menu.Items.Add(customItem);

        pill.MouseLeftButtonUp += (_, _) =>
        {
            menu.PlacementTarget = pill;
            menu.Placement = PlacementMode.Bottom;
            menu.IsOpen = true;
        };
        return pill;
    }

    private FrameworkElement MemberEffortPicker(AgentConfig member)
    {
        var levels = Store.SupportedReasoningEfforts(member.Driver, member.ModelId);
        if (levels.Count == 0) return new FrameworkElement { Visibility = Visibility.Collapsed };

        var effortInfo = Store.EffectiveReasoningEffortDisplay(member);
        var isExplicitEmpty = string.IsNullOrWhiteSpace(member.ReasoningEffort);
        var label = effortInfo.ShortLabel.Replace(" (默认)", "", StringComparison.Ordinal);

        var brain = ViewKit.Icon("brain", 8.5, isExplicitEmpty ? "TextTertiaryBrush" : "AppleBlueBrush");
        brain.FontWeight = FontWeights.Medium;
        var row = ViewKit.Row(3);
        row.Children.Add(brain);
        row.Children.Add(ViewKit.Caption(label, 10, isExplicitEmpty ? FontWeights.Regular : FontWeights.Medium,
            isExplicitEmpty ? "TextSecondaryBrush" : "AppleBlueBrush"));
        var chevron = ViewKit.Icon("chevron.up.chevron.down", 7.5, "TextTertiaryBrush");
        chevron.FontWeight = FontWeights.SemiBold;
        row.Children.Add(chevron);

        var fill = isExplicitEmpty
            ? ViewKit.Color("SubtlePillFillBrush")
            : WithAlpha(ViewKit.Color("AppleBlueBrush"), 0.11);
        var pill = PillBorder(fill, new Thickness(6, 2, 6, 2));
        pill.Child = row;
        ToolTipService.SetToolTip(pill, $"切换 {member.Name} 思考深度（当前：{effortInfo.ShortLabel}）");

        var menu = new ContextMenu { Placement = PlacementMode.Bottom };
        var defLabel = effortInfo.IsDefault && effortInfo.RawLevel.Length > 0
            ? $"跟随默认（{ModelCatalogService.EffortDisplayName(effortInfo.RawLevel)}）"
            : "跟随 CLI 默认";
        menu.Items.Add(MenuItemChecked(defLabel, isExplicitEmpty,
            () => Store.SwitchAgentReasoningEffort(member.Id, "")));
        menu.Items.Add(new Separator());
        foreach (var level in levels)
        {
            var chosen = member.ReasoningEffort == level;
            menu.Items.Add(MenuItemChecked(ModelCatalogService.EffortDisplayName(level), chosen,
                () => Store.SwitchAgentReasoningEffort(member.Id, level)));
        }

        pill.MouseLeftButtonUp += (_, _) =>
        {
            menu.PlacementTarget = pill;
            menu.Placement = PlacementMode.Bottom;
            menu.IsOpen = true;
        };
        return pill;
    }

    // MARK: - Small builders

    private static Border PillBorder(Color fill, Thickness padding) => new()
    {
        Background = new SolidColorBrush(fill),
        CornerRadius = new CornerRadius(5),
        Padding = padding,
        VerticalAlignment = VerticalAlignment.Center,
        Cursor = Cursors.Hand
    };

    private static Border Pill(string text, double size, FontWeight weight, string brushKey, Color fill,
        double fillOpacity, Thickness padding)
    {
        var pill = PillBorder(WithAlpha(fill, fillOpacity), padding);
        pill.Cursor = Cursors.Arrow;
        pill.Child = ViewKit.Caption(text, size, weight, brushKey);
        return pill;
    }

    /// `Label(title, systemImage: "checkmark")` — the theme's MenuItem template has no icon slot, so a
    /// chosen item prefixes the checkmark to the label text instead.
    private static MenuItem MenuItemChecked(string title, bool chosen, Action onClick)
    {
        var item = new MenuItem { Header = chosen ? "✓ " + title : title };
        item.Click += (_, _) => onClick();
        return item;
    }

    private static Color WithAlpha(Color color, double opacity) =>
        Color.FromArgb((byte)Math.Round(opacity * 255), color.R, color.G, color.B);
}
