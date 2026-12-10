using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// RoomHeaderView.swift — the top chrome of the detail canvas: the sidebar toggle, the member cluster
/// with its orchestrator picker / group members popovers, and the trailing utility capsule.
/// </summary>
public sealed class RoomHeaderView : StoreView
{
    private readonly Binding<bool> _sidebarVisible;
    private readonly Binding<bool> _showOrchestratorPicker;
    private readonly Binding<bool> _showGroupMembersPopover;
    private readonly Binding<bool> _showFreeInvitableMembers;
    private readonly Binding<bool> _showUndoCheckpointPopover;
    private readonly Binding<bool> _showOverviewInspector;
    private readonly string _activeOrchestratorName;
    private readonly Action _onAddAgent;
    private readonly Action<AgentConfig> _onEditAgent;

    private readonly Grid _root = HeaderRowGrid();
    private readonly Dictionary<string, FrameworkElement> _anchors = [];
    private readonly Dictionary<string, Popup> _popovers = [];

    public RoomHeaderView(OrchestratorStore store, Binding<bool> sidebarVisible, Binding<bool> showOrchestratorPicker,
        Binding<bool> showGroupMembersPopover, Binding<bool> showFreeInvitableMembers,
        Binding<bool> showUndoCheckpointPopover, Binding<bool> showOverviewInspector,
        string activeOrchestratorName, Action onAddAgent, Action<AgentConfig> onEditAgent) : base(store)
    {
        _sidebarVisible = sidebarVisible;
        _showOrchestratorPicker = showOrchestratorPicker;
        _showGroupMembersPopover = showGroupMembersPopover;
        _showFreeInvitableMembers = showFreeInvitableMembers;
        _showUndoCheckpointPopover = showUndoCheckpointPopover;
        _showOverviewInspector = showOverviewInspector;
        _activeOrchestratorName = activeOrchestratorName;
        _onAddAgent = onAddAgent;
        _onEditAgent = onEditAgent;

        // The three popover gates are shared `@State` toggles: the window flips
        // showUndoCheckpointPopover for the menu command, the popovers close themselves through the
        // same bindings. Syncing here keeps one source of truth.
        _showOrchestratorPicker.Changed += SyncPopovers;
        _showGroupMembersPopover.Changed += SyncPopovers;
        _showUndoCheckpointPopover.Changed += SyncPopovers;
        Unloaded += (_, _) =>
        {
            _showOrchestratorPicker.Changed -= SyncPopovers;
            _showGroupMembersPopover.Changed -= SyncPopovers;
            _showUndoCheckpointPopover.Changed -= SyncPopovers;
        };

        Content = _root;
    }

    protected override bool RefreshesOn(string? propertyName) => propertyName is null
        || propertyName is not (nameof(OrchestratorStore.ToastMessage)
            or nameof(OrchestratorStore.UsageEntries)
            or nameof(OrchestratorStore.GalaxySnapshot));

    private void SyncPopovers()
    {
        SyncPopover("orch", _showOrchestratorPicker.Value, BuildOrchestratorPickerSurface);
        SyncPopover("members", _showGroupMembersPopover.Value, BuildGroupMembersSurface);
        SyncPopover("undo", _showUndoCheckpointPopover.Value, BuildUndoSurface);
    }

    private void SyncPopover(string key, bool open, Func<UIElement> content)
    {
        if (open)
        {
            if (_popovers.TryGetValue(key, out var existing) && existing.IsOpen)
            {
                if (_anchors.TryGetValue(key, out var anchor)) existing.PlacementTarget = anchor;
                return;
            }
            var anchorElement = _anchors.GetValueOrDefault(key);
            if (anchorElement is null) return;
            var popup = Popovers.Show(anchorElement, Popovers.Surface(content(), new Thickness(0)));
            popup.Closed += (_, _) => { _popovers.Remove(key); CloseGate(key); };
            _popovers[key] = popup;
        }
        else if (_popovers.TryGetValue(key, out var old) && old.IsOpen)
        {
            old.IsOpen = false;
        }
    }

    private void CloseGate(string key)
    {
        switch (key)
        {
            case "orch": _showOrchestratorPicker.Value = false; break;
            case "members": _showGroupMembersPopover.Value = false; break;
            case "undo": _showUndoCheckpointPopover.Value = false; break;
        }
    }

    // MARK: - Layout

    /// `HStack(spacing: 8)` with two stretchable `windowDragArea` slots — a Grid, because the drag
    /// strips must stretch *and* stay hit-testable, which the shared `SpacedPanel` cannot do (it
    /// only stretches its null-background spacer element, and a transparent drag surface is not one).
    private static Grid HeaderRowGrid()
    {
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(96) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(96) });
        return grid;
    }

    protected override void Update()
    {
        _root.Children.Clear();
        var currentOrch = Store.ActiveOrchestrator;
        var orchBusy = currentOrch is { } orch && Store.RuntimeStates.GetValueOrDefault(orch.Id)?.IsBusy == true;
        var roomCrew = Store.CurrentRoomMembers;
        var satellites = roomCrew.Where(agent => agent.Id != currentOrch?.Id).ToList();
        var busyIds = new HashSet<string>(roomCrew
            .Where(agent => Store.RuntimeStates.GetValueOrDefault(agent.Id)?.IsBusy == true)
            .Select(agent => agent.Id));

        var toggle = SidebarToggle();
        Grid.SetColumn(toggle, 0);
        _root.Children.Add(toggle);

        var dragLeft = DragArea();
        Grid.SetColumn(dragLeft, 1);
        _root.Children.Add(dragLeft);

        var center = ViewKit.Column(3);
        var cluster = new IMessageGroupHeaderCluster(currentOrch, _activeOrchestratorName, orchBusy, satellites,
            busyIds, () => _showOrchestratorPicker.Value = !_showOrchestratorPicker.Value,
            () => _showGroupMembersPopover.Value = !_showGroupMembersPopover.Value);
        center.Children.Add(cluster);
        center.Children.Add(CaptionPill(currentOrch, roomCrew));
        Grid.SetColumn(center, 2);
        _root.Children.Add(center);

        var dragRight = DragArea();
        Grid.SetColumn(dragRight, 3);
        _root.Children.Add(dragRight);

        var utility = TopUtilityControls();
        Grid.SetColumn(utility, 4);
        _root.Children.Add(utility);
        SyncPopovers();
    }

    private FrameworkElement SidebarToggle()
    {
        var icon = ViewKit.Icon("sidebar.left", 13, "TextPrimaryBrush");
        icon.FontWeight = FontWeights.SemiBold;
        var button = new Border
        {
            Width = 32,
            Height = 32,
            CornerRadius = new CornerRadius(16),
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            Child = icon,
            Cursor = Cursors.Hand
        };
        ToolTipService.SetToolTip(button, _sidebarVisible.Value ? "收起任务栏" : "展开任务栏");
        button.MouseLeftButtonUp += (_, _) =>
        {
            _sidebarVisible.Value = !_sidebarVisible.Value;
            ToolTipService.SetToolTip(button, _sidebarVisible.Value ? "收起任务栏" : "展开任务栏");
        };
        // `.frame(width: 96, alignment: .leading)`
        var holder = new Border { Width = 96, Child = button, HorizontalAlignment = HorizontalAlignment.Left };
        return holder;
    }

    /// `windowDragArea` — a transparent strip with a `WindowDragGesture`.
    private FrameworkElement DragArea()
    {
        var area = new Border
        {
            Background = Brushes.Transparent,
            Height = 32,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        area.MouseLeftButtonDown += (_, _) =>
        {
            if (Window.GetWindow(this) is { } window)
            {
                try { window.DragMove(); } catch { }
            }
        };
        return area;
    }

    private FrameworkElement CaptionPill(AgentConfig? currentOrch, List<AgentConfig> roomCrew)
    {
        var row = ViewKit.Row(5);

        var name = ViewKit.Caption(_activeOrchestratorName, 11.5, FontWeights.SemiBold, "TextPrimaryBrush");
        name.MaxWidth = 140;
        name.HorizontalAlignment = HorizontalAlignment.Left;
        var chevron = ViewKit.Icon("chevron.up.chevron.down", 8, "TextTertiaryBrush");
        chevron.FontWeight = FontWeights.SemiBold;
        var nameButton = ViewKit.Row(3);
        nameButton.Children.Add(name);
        nameButton.Children.Add(chevron);
        var nameClick = new Border
        {
            Background = Brushes.Transparent,
            Padding = new Thickness(0),
            VerticalAlignment = VerticalAlignment.Center,
            Cursor = Cursors.Hand,
            Child = nameButton
        };
        ToolTipService.SetToolTip(nameClick, currentOrch is { } orch
            ? $"当前总控：{orch.Name} · {Store.EffectiveModelDisplay(orch).ShortLabel}（点击切换总控）"
            : "点击切换总控");
        nameClick.MouseLeftButtonUp += (_, _) => _showOrchestratorPicker.Value = !_showOrchestratorPicker.Value;
        _anchors["orch"] = nameClick;
        row.Children.Add(nameClick);

        row.Children.Add(ViewKit.Caption("·", 11, FontWeights.Normal, "TextTertiaryBrush"));

        var memberLabel = ViewKit.Caption($"{roomCrew.Count} 位成员", 11, FontWeights.Medium, "TextSecondaryBrush");
        var plus = ViewKit.Icon("plus.circle.fill", 10.5, "TextTertiaryBrush");
        var memberButton = ViewKit.Row(3);
        memberButton.Children.Add(memberLabel);
        memberButton.Children.Add(plus);
        var memberClick = new Border
        {
            Background = Brushes.Transparent,
            VerticalAlignment = VerticalAlignment.Center,
            Cursor = Cursors.Hand,
            Child = memberButton
        };
        ToolTipService.SetToolTip(memberClick, "管理本群成员、切换型号或邀请新同事");
        memberClick.MouseLeftButtonUp += (_, _) => _showGroupMembersPopover.Value = !_showGroupMembersPopover.Value;
        _anchors["members"] = memberClick;
        row.Children.Add(memberClick);

        return new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(10, 3, 10, 3),
            Child = row
        };
    }

    private FrameworkElement TopUtilityControls()
    {
        var row = ViewKit.Row(2);

        if (Store.CanUndoCurrentRoom || Store.IsUndoingInCurrentRoom || _showUndoCheckpointPopover.Value)
        {
            UIElement glyph;
            if (Store.IsUndoingInCurrentRoom)
            {
                glyph = new SidebarRunningSpinner { Width = 12, Height = 12 };
            }
            else
            {
                var undoIcon = ViewKit.Icon("arrow.uturn.backward", 12,
                    _showUndoCheckpointPopover.Value ? "AppleBlueBrush" : "TextSecondaryBrush");
                undoIcon.FontWeight = FontWeights.Medium;
                glyph = undoIcon;
            }
            var undoButton = new Border
            {
                Width = 28,
                Height = 28,
                CornerRadius = new CornerRadius(14),
                Background = _showUndoCheckpointPopover.Value
                    ? new SolidColorBrush(WithAlpha(ViewKit.Color("AppleBlueBrush"), 0.14))
                    : Brushes.Transparent,
                Child = glyph,
                Cursor = Cursors.Hand
            };
            ToolTipService.SetToolTip(undoButton, "检查点回退：查看上一轮文件改动并选择回退方式");
            if (!Store.IsUndoingInCurrentRoom)
            {
                undoButton.MouseLeftButtonUp += (_, _) =>
                {
                    Store.RefreshCanUndoForCurrentRoom();
                    _showUndoCheckpointPopover.Value = !_showUndoCheckpointPopover.Value;
                };
            }
            _anchors["undo"] = undoButton;
            row.Children.Add(undoButton);
        }
        else
        {
            _anchors.Remove("undo");
        }

        var overviewIcon = ViewKit.Icon("doc.text.magnifyingglass", 12,
            _showOverviewInspector.Value ? "AppleBlueBrush" : "TextSecondaryBrush");
        overviewIcon.FontWeight = FontWeights.Medium;
        var overviewButton = new Border
        {
            Width = 28,
            Height = 28,
            CornerRadius = new CornerRadius(14),
            Background = _showOverviewInspector.Value
                ? new SolidColorBrush(WithAlpha(ViewKit.Color("AppleBlueBrush"), 0.14))
                : Brushes.Transparent,
            Child = overviewIcon,
            Cursor = Cursors.Hand
        };
        ToolTipService.SetToolTip(overviewButton, "展开或收起任务摘要面板（⌘I）");
        overviewButton.MouseLeftButtonUp += (_, _) => _showOverviewInspector.Value = !_showOverviewInspector.Value;
        row.Children.Add(overviewButton);

        var folderIcon = ViewKit.Icon("folder", 12.5, "TextSecondaryBrush");
        folderIcon.FontWeight = FontWeights.Medium;
        var folderButton = new Border
        {
            Width = 28,
            Height = 28,
            Child = folderIcon,
            Cursor = Cursors.Hand,
            Background = Brushes.Transparent
        };
        ToolTipService.SetToolTip(folderButton, "在访达中打开当前任务文件夹");
        folderButton.MouseLeftButtonUp += (_, _) => Store.OpenCurrentRoomFolder();
        row.Children.Add(folderButton);

        var capsule = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(4, 0, 4, 0),
            Height = 32,
            Child = row,
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Center
        };
        // `.frame(width: 96, alignment: .trailing)`
        var holder = new Border { Width = 96, Child = capsule, HorizontalAlignment = HorizontalAlignment.Right };
        return holder;
    }

    // MARK: - Popover surfaces

    private UIElement BuildOrchestratorPickerSurface()
    {
        var enabledAgents = Store.CurrentRoomMembers;

        var stack = ViewKit.Column(6);
        var header = ViewKit.Row(0);
        header.Children.Add(ViewKit.Caption("选择本群总控", 11.5, FontWeights.Medium, "TextSecondaryBrush"));
        header.Children.Add(ShellKit.Spacer());
        header.Children.Add(ViewKit.Caption($"{enabledAgents.Count} 位可用", 10.5, FontWeights.Normal,
            "TextTertiaryBrush", monospacedDigits: true));
        stack.Children.Add(new Border { Padding = new Thickness(10, 6, 10, 0), Child = header });

        var list = new StackPanel();
        foreach (var agent in enabledAgents)
        {
            list.Children.Add(OrchestratorPickerRow(agent,
                Store.EffectiveModelDisplay(agent).ShortLabel,
                agent.Id == Store.ActiveOrchestrator?.Id,
                Store.RuntimeStates.GetValueOrDefault(agent.Id)?.IsBusy == true));
        }
        stack.Children.Add(new ScrollViewer
        {
            Content = new Border { Padding = new Thickness(4, 0, 4, 0), Child = list },
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            MaxHeight = 240
        });

        stack.Children.Add(new Separator { Margin = new Thickness(6, 0, 6, 0) });

        var add = ViewKit.Row(7);
        var addIcon = ViewKit.Icon("plus.circle", 12.5, "AppleBlueBrush");
        addIcon.FontWeight = FontWeights.Medium;
        add.Children.Add(addIcon);
        add.Children.Add(ViewKit.Caption("添加新 AI 成员…", 12, FontWeights.Medium, "AppleBlueBrush"));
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
        addButton.MouseLeftButtonUp += (_, _) =>
        {
            _showOrchestratorPicker.Value = false;
            _onAddAgent();
        };
        stack.Children.Add(addButton);

        return new Border { Padding = new Thickness(8), Width = 288, Child = stack };
    }

    private FrameworkElement OrchestratorPickerRow(AgentConfig agent, string modelLabel, bool isSelected, bool isBusy)
    {
        var avatar = new ModelBrandAvatarView(agent, agent.Name, 22);

        var nameRow = ViewKit.Row(5);
        nameRow.Children.Add(ViewKit.Caption(agent.Name, 12.5, isSelected ? FontWeights.SemiBold : FontWeights.Medium,
            "TextPrimaryBrush"));
        nameRow.Children.Add(ViewKit.Caption($"@{agent.Handle}", 10.5, FontWeights.Normal, "TextTertiaryBrush"));

        var text = ViewKit.Column(1.5);
        text.Children.Add(nameRow);
        text.Children.Add(ViewKit.Caption($"{modelLabel} · {agent.RoleSummary}", 10.5, FontWeights.Normal,
            "TextSecondaryBrush"));
        var textHost = new Border { Child = text, HorizontalAlignment = HorizontalAlignment.Stretch };

        var selectContent = ViewKit.Row(9);
        selectContent.Children.Add(avatar);
        selectContent.Children.Add(textHost);
        selectContent.Children.Add(ShellKit.Spacer());
        if (isSelected)
        {
            var check = ViewKit.Icon("checkmark", 11.5, "AppleBlueBrush");
            check.FontWeight = FontWeights.SemiBold;
            check.VerticalAlignment = VerticalAlignment.Center;
            selectContent.Children.Add(check);
        }
        var selectHost = new Border
        {
            Background = Brushes.Transparent,
            Padding = new Thickness(0),
            Cursor = Cursors.Hand,
            Child = selectContent
        };
        selectHost.MouseLeftButtonUp += (_, _) =>
        {
            Store.SelectOrchestrator(agent.Id);
            _showOrchestratorPicker.Value = false;
        };

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(selectHost, 0);
        grid.Children.Add(selectHost);

        var editIcon = ViewKit.Icon("slider.horizontal.3", 11, "TextTertiaryBrush");
        var editButton = new Border
        {
            Width = 22,
            Height = 22,
            Background = Brushes.Transparent,
            Cursor = Cursors.Hand,
            Child = editIcon,
            Margin = new Thickness(6, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center
        };
        ToolTipService.SetToolTip(editButton, $"编辑 {agent.Name}");
        editButton.MouseLeftButtonUp += (_, _) =>
        {
            _showOrchestratorPicker.Value = false;
            _onEditAgent(agent);
        };
        var editHost = new Border { Child = editButton, VerticalAlignment = VerticalAlignment.Center };

        var row = new Border
        {
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(9, 7, 9, 7),
            Child = grid,
            Background = isSelected ? ViewKit.Brush("SidebarRowSelectedFillBrush") : Brushes.Transparent
        };
        row.MouseEnter += (_, _) =>
        {
            if (!isSelected) row.Background = ViewKit.Brush("SidebarRowHoverFillBrush");
            if (!grid.Children.Contains(editHost))
            {
                Grid.SetColumn(editHost, 1);
                grid.Children.Add(editHost);
            }
        };
        row.MouseLeave += (_, _) =>
        {
            if (!isSelected) row.Background = Brushes.Transparent;
            grid.Children.Remove(editHost);
        };

        return row;
    }

    private UIElement BuildGroupMembersSurface() =>
        new GroupMembersPopover(Store, _showFreeInvitableMembers, OnAddFromPopover, OnEditFromPopover);

    private void OnAddFromPopover()
    {
        _showGroupMembersPopover.Value = false;
        _onAddAgent();
    }

    private void OnEditFromPopover(AgentConfig agent)
    {
        _showGroupMembersPopover.Value = false;
        _onEditAgent(agent);
    }

    private UIElement BuildUndoSurface() => new CheckpointUndoPopover(Store, _showUndoCheckpointPopover);

    private static Color WithAlpha(Color color, double opacity) =>
        Color.FromArgb((byte)Math.Round(opacity * 255), color.R, color.G, color.B);
}
