using System.ComponentModel;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using CrackCrew.App.Views;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// MainWindowView.swift + the window parts of GlassCrewApp.swift — the macOS 26 window shell: the
/// 协作 menu bar, the storage-error banner, the sidebar + detail canvas (header, watchdog HUD,
/// timeline or empty canvas, composer, floating todo overlay), the usage/galaxy switches, the
/// overview inspector, drag & drop, the sheets and the save-before-quit flow.
/// </summary>
public partial class MainWindowView : Window
{
    private readonly OrchestratorStore _store;

    // The `@State` values of MainWindowView.swift, shared with the child views as bindings.
    private readonly Binding<bool> _sidebarVisible = new(true);
    private readonly Binding<string> _inputText = new("");
    private readonly Binding<bool> _followsLatest = new(true);
    private readonly Binding<Dictionary<Guid, Guid>> _savedChatAnchors = new([]);
    private readonly Binding<Guid?> _visibleChatAnchor = new(null);
    private readonly Binding<Dictionary<Guid, int>> _historyLimits = new([]);
    private readonly Binding<bool> _isDropTargeted = new(false);
    private readonly Binding<bool> _showOrchestratorPicker = new(false);
    private readonly Binding<bool> _showGroupMembersPopover = new(false);
    private readonly Binding<bool> _showNewTaskCrewPopover = new(false);
    private readonly Binding<HashSet<string>> _customNewTaskIds = new([]);
    private readonly Binding<bool> _showFreeInvitableMembers = new(false);
    private readonly Binding<bool> _showFreeNewTaskMembers = new(false);
    private readonly Binding<bool> _showPermissionPopover = new(false);
    private readonly Binding<bool> _showUndoCheckpointPopover = new(false);
    private readonly Binding<bool> _showGalaxyView = new(false);
    private readonly Binding<bool> _showUsageView = new(false);
    private readonly Binding<bool> _showOverviewInspector = new(false);
    private readonly Binding<bool> _isTodoCardExpanded = new(false);
    private readonly Binding<int> _mentionSelectedIndex = new(0);
    private readonly Binding<string?> _mentionDismissedAtText = new(null);

    private Guid? _lastSelectedRoomId;
    private string _layoutKey = "";
    private double _topChromeHeight = 68;

    private Border _bannerHost = null!;
    private Grid _contentHost = null!;
    private Border _toastHost = null!;
    private Grid _dropOverlay = null!;
    private Border _dropScrim = null!;
    private Grid _loadingOverlay = null!;
    private Grid _rootHost = null!;
    private Border? _todoOverlayHost;

    public MainWindowView(OrchestratorStore store)
    {
        _store = store;
        InitializeComponent();

        var menu = AppMenu.Build(_store);
        AppMenu.RegisterShortcuts(this, _store);
        _bannerHost = new Border { Visibility = Visibility.Collapsed };

        _contentHost = new Grid();
        var contentHostBorder = new Border { Child = _contentHost };

        _rootHost = new Grid();
        _rootHost.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _rootHost.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _rootHost.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        Grid.SetRow(menu, 0);
        _rootHost.Children.Add(menu);
        Grid.SetRow(_bannerHost, 1);
        _rootHost.Children.Add(_bannerHost);
        Grid.SetRow(contentHostBorder, 2);
        _rootHost.Children.Add(contentHostBorder);

        _dropOverlay = BuildDropOverlay();
        _dropOverlay.Visibility = Visibility.Collapsed;
        Grid.SetRowSpan(_dropOverlay, 3);
        _rootHost.Children.Add(_dropOverlay);
        _toastHost = new Border { VerticalAlignment = VerticalAlignment.Bottom, IsHitTestVisible = false };
        Grid.SetRowSpan(_toastHost, 3);
        _rootHost.Children.Add(_toastHost);

        _loadingOverlay = BuildLoadingOverlay();
        _loadingOverlay.Visibility = Visibility.Collapsed;
        Grid.SetRowSpan(_loadingOverlay, 3);
        _rootHost.Children.Add(_loadingOverlay);

        Root.Children.Add(_rootHost);

        _isDropTargeted.Changed += ApplyDropTargetState;
        _sidebarVisible.Changed += Update;
        _showGalaxyView.Changed += Update;
        _showUsageView.Changed += Update;
        _showOverviewInspector.Changed += Update;

        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
        Closing += (_, args) => QuitGuard.SaveThenClose(this, args, _store);

        AllowDrop = true;
        DragEnter += OnDragOver;
        DragOver += OnDragOver;
        DragLeave += (_, _) => _isDropTargeted.Value = false;
        Drop += OnDrop;
    }

    private void OnLoaded(object sender, RoutedEventArgs args)
    {
        _store.PropertyChanged += OnStorePropertyChanged;
        AppShell.OpenWatchdogSheet += OnOpenWatchdogSheet;
        AppShell.OpenSettingsSheet += OnOpenSettingsSheet;
        AppShell.OpenAddAgentSheet += OnOpenAddAgentSheet;
        AppShell.OpenCheckpointPreview += OnOpenCheckpointPreview;
        AppShell.ToggleGalaxyView += OnToggleGalaxyView;
        AppShell.ToggleUsageView += OnToggleUsageView;
        AppShell.ToggleOverviewInspector += OnToggleOverviewInspector;
        AppMenu.AppAppearanceChanged += OnAppearanceChanged;
        Update();
    }

    private void OnUnloaded(object sender, RoutedEventArgs args)
    {
        _store.PropertyChanged -= OnStorePropertyChanged;
        AppShell.OpenWatchdogSheet -= OnOpenWatchdogSheet;
        AppShell.OpenSettingsSheet -= OnOpenSettingsSheet;
        AppShell.OpenAddAgentSheet -= OnOpenAddAgentSheet;
        AppShell.OpenCheckpointPreview -= OnOpenCheckpointPreview;
        AppShell.ToggleGalaxyView -= OnToggleGalaxyView;
        AppShell.ToggleUsageView -= OnToggleUsageView;
        AppShell.ToggleOverviewInspector -= OnToggleOverviewInspector;
        AppMenu.AppAppearanceChanged -= OnAppearanceChanged;
    }

    /// The theme brushes swap through DynamicResource, but every view captured its brushes at build
    /// time (`ViewKit.Brush`), so the shell rebuilds itself with the new scheme.
    private void OnAppearanceChanged(AppAppearanceMode mode) => Update();

    private void OnStorePropertyChanged(object? sender, PropertyChangedEventArgs e) => AppMenu.OnUI(Update);

    private string ActiveOrchestratorName => _store.ActiveOrchestrator?.Name ?? "总控";

    // MARK: - Shell composition (`.onChange` + the body's if/else)

    private void Update()
    {
        // `.onChange(of: store.selectedRoomId)` — collapse the todo card, close the undo popover.
        if (_store.SelectedRoomId != _lastSelectedRoomId)
        {
            _lastSelectedRoomId = _store.SelectedRoomId;
            _isTodoCardExpanded.Value = false;
            _showUndoCheckpointPopover.Value = false;
        }

        RefreshStorageBanner();
        RefreshLoadingOverlay();
        RefreshToast();

        var room = _store.CurrentRoom;
        var key = string.Create(CultureInfo.InvariantCulture,
            $"{_sidebarVisible.Value}|{_showUsageView.Value}|{_showGalaxyView.Value}|{_showOverviewInspector.Value}" +
            $"|{room?.Id.ToString() ?? "-"}|{room?.Messages.Count == 0}|{room?.Title}|{ActiveOrchestratorName}" +
            $"|{(room?.Todos is { Count: > 0 })}|dark={ViewKit.IsDark}");
        if (key != _layoutKey)
        {
            _layoutKey = key;
            RebuildContent(room);
        }
    }

    /// The `HStack { sidebar; if usage … else if galaxy … else { detail + inspector } }` of the body.
    private void RebuildContent(TaskRoom? room)
    {
        _contentHost.Children.Clear();
        _contentHost.ColumnDefinitions.Clear();

        var columns = 0;
        if (_sidebarVisible.Value)
        {
            _contentHost.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(222) });
            var sidebar = new RoomSidebarView(_store, _showGalaxyView, _showUsageView, _showNewTaskCrewPopover,
                _customNewTaskIds, _showFreeNewTaskMembers, OpenSettingsSheet);
            Grid.SetColumn(sidebar, columns++);
            _contentHost.Children.Add(sidebar);
        }

        if (_showUsageView.Value)
        {
            _contentHost.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var usage = new UsageDashboardView(_store, OnCloseUsage, OnUsageJumpToRoom);
            Grid.SetColumn(usage, columns++);
            _contentHost.Children.Add(usage);
        }
        else if (_showGalaxyView.Value)
        {
            _contentHost.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var galaxy = new GalaxyView(_store, OnCloseGalaxy, OnGalaxyJumpToRoom);
            Grid.SetColumn(galaxy, columns++);
            _contentHost.Children.Add(galaxy);
        }
        else
        {
            _contentHost.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var detail = BuildDetailCanvas(room);
            Grid.SetColumn(detail, columns++);
            _contentHost.Children.Add(detail);
            // `.background(GlassTheme.detailCanvasBackground(scheme))`
            detail.Background = ViewKit.Brush("DetailCanvasBackgroundBrush");

            if (_showOverviewInspector.Value && room is { } currentRoom)
            {
                _contentHost.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(300) });
                var inspector = new RoomOverviewInspectorView(_store, currentRoom, CloseOverviewInspector,
                    roomId => _store.SelectRoom(roomId), OpenCheckpointPreview);
                Grid.SetColumn(inspector, columns++);
                _contentHost.Children.Add(inspector);
            }
        }
    }

    private void OpenSettingsSheet() => ShowSheet(new SettingsSheetView(_store));
    private void OpenAddAgentSheet() => ShowSheet(new AgentEditorSheet(_store, null));
    private void OpenWatchdogSheet() => ShowSheet(new WatchdogSetupSheet(_store));

    /// `.sheet(item: $editingAgent)`
    private void EditAgent(AgentConfig agent) => ShowSheet(new AgentEditorSheet(_store, agent));

    private void ShowSheet(UIElement content)
    {
        var sheet = new SheetWindow(content) { Owner = this };
        sheet.ShowDialog();
    }

    private void CloseOverviewInspector()
    {
        _showGalaxyView.Value = false;
        _showUsageView.Value = false;
        _showOverviewInspector.Value = false;
    }

    private void OpenCheckpointPreview()
    {
        _store.RefreshCanUndoForCurrentRoom();
        _showUndoCheckpointPopover.Value = true;
    }

    private void OnCloseUsage()
    {
        _showUsageView.Value = false;
    }

    private void OnUsageJumpToRoom(Guid roomId)
    {
        _store.SelectRoom(roomId);
        _showUsageView.Value = false;
        _showGalaxyView.Value = false;
    }

    private void OnCloseGalaxy()
    {
        _showGalaxyView.Value = false;
    }

    private void OnGalaxyJumpToRoom(Guid roomId)
    {
        _store.SelectRoom(roomId);
        _showGalaxyView.Value = false;
        _showUsageView.Value = false;
    }

    // MARK: - Detail canvas

    /// The `detailCanvas` of MainWindowView.swift.
    private Grid BuildDetailCanvas(TaskRoom? room)
    {
        var canvas = new Grid();
        canvas.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        canvas.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        canvas.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var header = ViewKit.Column(6);
        var headerView = new RoomHeaderView(_store, _sidebarVisible, _showOrchestratorPicker, _showGroupMembersPopover,
            _showFreeInvitableMembers, _showUndoCheckpointPopover, _showOverviewInspector, ActiveOrchestratorName,
            OpenAddAgentSheet, EditAgent);
        header.Children.Add(new Border
        {
            Padding = new Thickness(18, 11, 18, 4),
            Child = headerView
        });
        header.Children.Add(new WatchdogBannerView(_store));
        header.SizeChanged += (_, args) =>
        {
            // `topChromeHeight = max(47, newHeight)` drives the todo overlay's top inset.
            _topChromeHeight = Math.Max(47, args.NewSize.Height);
            RefreshTodoOverlayMargin();
        };
        Grid.SetRow(header, 0);
        canvas.Children.Add(header);

        var center = room is not null && room.Messages.Count == 0
            ? EmptyCanvas(room)
            : new ChatTimelineView(_store, _followsLatest, _savedChatAnchors, _visibleChatAnchor, _historyLimits);
        if (center is ChatTimelineView timeline)
        {
            // `detailWidth = max(480, proxy.size.width)` — the bubble canvas width, read on resize.
            timeline.DetailWidth = Math.Max(480, canvas.ActualWidth);
            canvas.SizeChanged += (_, args) => timeline.DetailWidth = Math.Max(480, args.NewSize.Width);
        }
        Grid.SetRow(center, 1);
        canvas.Children.Add(center);

        var composer = new MessageComposerView(_store, _inputText, _mentionSelectedIndex, _mentionDismissedAtText,
            _showPermissionPopover, ActiveOrchestratorName);
        // The row goes on the wrapper: it is the element added to the canvas, not the composer.
        var composerHost = new Border
        {
            Padding = new Thickness(20, 8, 20, 16),
            Child = composer
        };
        Grid.SetRow(composerHost, 2);
        canvas.Children.Add(composerHost);

        // `.overlay(alignment: .topTrailing)` — the floating todo card. It wraps the canvas in an
        // outer single-cell grid instead of joining the canvas itself: a Grid child participates in
        // Auto-row sizing, so the card sitting in the header row would stretch the header by its own
        // margin and re-fire SizeChanged — a monotonic layout storm.
        var canvasHost = new Grid();
        canvasHost.Children.Add(canvas);
        if (room is { } currentRoom && currentRoom.Todos is { Count: > 0 } todos)
        {
            _todoOverlayHost = new Border
            {
                VerticalAlignment = VerticalAlignment.Top,
                HorizontalAlignment = HorizontalAlignment.Right,
                Child = new FloatingTodoOverlayView(currentRoom.Id, todos, _store, _isTodoCardExpanded)
            };
            RefreshTodoOverlayMargin(_todoOverlayHost);
            canvasHost.Children.Add(_todoOverlayHost);
        }
        else
        {
            _todoOverlayHost = null;
        }

        return canvasHost;
    }

    private void RefreshTodoOverlayMargin(Border? overlayHost = null)
    {
        // The host lives in the detail canvas (rebuilt by RebuildContent), not in `_contentHost`,
        // so the parameterless scan below could never find it — keep the reference instead.
        var host = overlayHost ?? _todoOverlayHost;
        if (host is null) return;
        var topInset = Math.Max(54, _topChromeHeight + 6);
        host.Margin = new Thickness(0, topInset, 18, 0);
    }

    /// `emptyCanvasView(for:)` — the triad emblem + hint for a fresh room.
    private FrameworkElement EmptyCanvas(TaskRoom room)
    {
        var title = room.Title is "新任务" or "欢迎工作台" ? "开始新任务" : room.Title;
        var stack = ViewKit.Column(14);
        stack.Children.Add(ShellKit.Spacer());
        stack.Children.Add(new AppleTriadEmblem
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 0, 0, 2)
        });
        var titleText = ViewKit.Caption(title, 20, FontWeights.SemiBold, "TextPrimaryBrush");
        titleText.TextAlignment = TextAlignment.Center;
        titleText.HorizontalAlignment = HorizontalAlignment.Center;
        stack.Children.Add(titleText);
        var hint = ViewKit.Body($"直接输入将由总控 {ActiveOrchestratorName} 统筹，键入 @ 可随时指定协作", 12.5,
            FontWeights.Normal, "TextSecondaryBrush", TextAlignment.Center);
        hint.HorizontalAlignment = HorizontalAlignment.Center;
        stack.Children.Add(hint);
        stack.Children.Add(ShellKit.Spacer());
        return stack;
    }

    // MARK: - Storage banner (GlassCrewApp.swift safeAreaInset)

    private void RefreshStorageBanner()
    {
        var issue = _store.StorageReadOnlyError ?? _store.StorageWriteError ?? _store.UsageWriteError;
        if (issue is null)
        {
            _bannerHost.Visibility = Visibility.Collapsed;
            _bannerHost.Child = null;
            return;
        }

        var icon = Icons.Element("exclamationmark.triangle", 14, ViewKit.Brush("AppleOrangeBrush"));
        var text = new TextBox
        {
            Text = issue,
            FontSize = 13,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            IsReadOnly = true,
            TextWrapping = TextWrapping.Wrap,
            IsTabStop = false
        };
        var label = new StackPanel { Orientation = Orientation.Horizontal };
        label.Children.Add(new Border { Child = icon, Padding = new Thickness(0, 0, 7, 0) });
        label.Children.Add(text);

        var row = new Grid();
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(label, 0);
        row.Children.Add(label);

        Button action;
        if (_store.StorageReadOnlyError is not null)
        {
            action = ViewKit.TextButton("打开数据目录", 13, FontWeights.Regular, "TextPrimaryBrush",
                new Thickness(12, 6, 12, 6));
            action.Click += (_, _) => _store.OpenWorkspaceRootFolder();
        }
        else
        {
            action = ViewKit.TextButton("重试保存", 13, FontWeights.Regular, "TextPrimaryBrush",
                new Thickness(12, 6, 12, 6));
            action.Click += (_, _) => _ = _store.FinishSaving();
        }
        Grid.SetColumn(action, 1);
        row.Children.Add(action);

        _bannerHost.Child = new Border
        {
            Background = ViewKit.Brush("GlassMaterialBrush"),
            Padding = new Thickness(10),
            Child = row
        };
        _bannerHost.Visibility = Visibility.Visible;
    }

    // MARK: - Loading overlay (`.disabled(store.isLoadingData)` + `ProgressView("正在打开任务记录")`)

    private Grid BuildLoadingOverlay()
    {
        var stack = ViewKit.Column(12);
        stack.Children.Add(new SidebarRunningSpinner
        {
            Width = 22,
            Height = 22,
            HorizontalAlignment = HorizontalAlignment.Center
        });
        var label = ViewKit.Caption("正在打开任务记录", 13, FontWeights.Normal, "TextSecondaryBrush");
        label.HorizontalAlignment = HorizontalAlignment.Center;
        stack.Children.Add(label);
        var card = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCard"),
            Padding = new Thickness(28, 22, 28, 22),
            Child = stack
        };
        var overlay = new Grid();
        overlay.Children.Add(card);
        overlay.SetCurrentValue(VisibilityProperty, Visibility.Collapsed);
        return overlay;
    }

    private void RefreshLoadingOverlay()
    {
        var loading = _store.IsLoadingData;
        _loadingOverlay.Visibility = loading ? Visibility.Visible : Visibility.Collapsed;
        // `.disabled(store.isLoadingData)` — the whole shell ignores input while the profile loads.
        _rootHost.IsEnabled = !loading;
    }

    // MARK: - Toast capsule

    private void RefreshToast()
    {
        var toast = _store.ToastMessage;
        if (toast is null)
        {
            _toastHost.Child = null;
            return;
        }
        var text = ViewKit.Caption(toast, 12, FontWeights.Medium, "TextPrimaryBrush");
        _toastHost.Child = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(14, 7, 14, 7),
            Margin = new Thickness(0, 0, 0, 82),
            HorizontalAlignment = HorizontalAlignment.Center,
            Child = text
        };
    }

    // MARK: - Drag & drop of files

    private Grid BuildDropOverlay()
    {
        _dropScrim = new Border
        {
            Background = ViewKit.IsDark
                ? new SolidColorBrush(Color.FromArgb(89, 0, 0, 0))
                : new SolidColorBrush(Color.FromArgb(89, 255, 255, 255))
        };
        var stack = ViewKit.Column(10);
        stack.HorizontalAlignment = HorizontalAlignment.Center;
        stack.VerticalAlignment = VerticalAlignment.Center;
        var icon = ViewKit.Icon("doc.badge.plus", 32, "TextPrimaryBrush");
        icon.FontWeight = FontWeights.Light;
        stack.Children.Add(icon);
        var headline = ViewKit.Caption("松开添加到当前任务共享区", 15, FontWeights.SemiBold, "TextPrimaryBrush");
        headline.HorizontalAlignment = HorizontalAlignment.Center;
        stack.Children.Add(headline);
        var detail = ViewKit.Caption("群内所有 AI 成员立即可读", 12, FontWeights.Normal, "TextSecondaryBrush");
        detail.HorizontalAlignment = HorizontalAlignment.Center;
        stack.Children.Add(detail);
        var card = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCard"),
            CornerRadius = new CornerRadius(24),
            Padding = new Thickness(36, 28, 36, 28),
            Child = stack
        };
        var overlay = new Grid();
        overlay.Children.Add(_dropScrim);
        overlay.Children.Add(card);
        return overlay;
    }

    private void ApplyDropTargetState()
    {
        var targeted = _isDropTargeted.Value;
        if (targeted && _dropOverlay.Visibility != Visibility.Visible)
        {
            // re-tint at show time — the overlay outlives theme switches
            _dropScrim.Background = ViewKit.IsDark
                ? new SolidColorBrush(Color.FromArgb(89, 0, 0, 0))
                : new SolidColorBrush(Color.FromArgb(89, 255, 255, 255));
            ViewKit.Fade(_dropOverlay, true, 0.18);
        }
        else if (!targeted && _dropOverlay.Visibility == Visibility.Visible) ViewKit.Fade(_dropOverlay, false, 0.18);
    }

    private static bool HasFileDrop(IDataObject data) =>
        data.GetDataPresent(DataFormats.FileDrop);

    private void OnDragOver(object sender, DragEventArgs args)
    {
        if (_store.CurrentRoom is null || !HasFileDrop(args.Data))
        {
            args.Effects = DragDropEffects.None;
            args.Handled = true;
            if (_isDropTargeted.Value) _isDropTargeted.Value = false;
            return;
        }
        args.Effects = DragDropEffects.Copy;
        args.Handled = true;
        if (!_isDropTargeted.Value) _isDropTargeted.Value = true;
    }

    private void OnDrop(object sender, DragEventArgs args)
    {
        _isDropTargeted.Value = false;
        var room = _store.CurrentRoom;
        if (room is null || !HasFileDrop(args.Data))
        {
            args.Handled = true;
            return;
        }
        if (args.Data.GetData(DataFormats.FileDrop) is string[] { Length: > 0 } paths)
        {
            _store.AttachFiles(paths, room.Id);
        }
        args.Handled = true;
    }

    // MARK: - AppShell notifications (`.onReceive`)

    private void OnOpenWatchdogSheet() => OpenWatchdogSheet();
    private void OnOpenSettingsSheet() => OpenSettingsSheet();
    private void OnOpenAddAgentSheet() => OpenAddAgentSheet();
    private void OnOpenCheckpointPreview() => OpenCheckpointPreview();
    private void OnToggleGalaxyView()
    {
        _showUsageView.Value = false;
        _showGalaxyView.Value = !_showGalaxyView.Value;
    }
    private void OnToggleUsageView()
    {
        _showGalaxyView.Value = false;
        _showUsageView.Value = !_showUsageView.Value;
    }
    private void OnToggleOverviewInspector()
    {
        _showGalaxyView.Value = false;
        _showUsageView.Value = false;
        _showOverviewInspector.Value = !_showOverviewInspector.Value;
    }
}
