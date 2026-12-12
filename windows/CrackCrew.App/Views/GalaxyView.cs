using System.Diagnostics;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// GalaxyView.swift — the Apple-style 3-level semantic-zoom galaxy memory map (LOD macro nebulae /
/// mid main stars / close all documents) with hybrid RAG search, kind filter, pan & zoom and the
/// floating star inspector.
/// </summary>
public sealed class GalaxyView : StoreView
{
    // The `@State` fields of the Swift view.
    private string _searchQuery = "";
    private List<GalaxySearchHit> _searchHits = [];
    private GalaxyNodeKind? _activeKindFilter;
    private double _zoom = 1.0;
    private double _panX;
    private double _panY;
    private double _dragStartPanX;
    private double _dragStartPanY;
    private double _pinchStartZoom = 1.0;
    private GalaxyNode? _selectedNode;
    private string? _hoveredNodeId;
    private GalaxyQuadtree? _quadtree;
    private GalaxyEdgeIndex? _edgeIndex;
    private Dictionary<string, GalaxyNode> _indexedNodes = [];

    private readonly Action<Guid> _onJumpToRoom;
    private readonly Action _onClose;

    private DateTimeOffset _lastIndexedAt = DateTimeOffset.MinValue;
    private DispatcherTimer? _searchDebounce;
    private string? _pendingSearch;
    private int _searchRequest;
    private int _spatialRequest;
    private Popup? _filterPopup;
    private bool _dragging;
    private bool _dragMoved;
    private Point _dragOrigin;
    private double _pixelsPerDip = 1.0;

    // Static skeleton; Update() refreshes the slots.
    private readonly GalaxyCanvas _canvas = new();
    private readonly Border _backdrop = new();
    private readonly Border _searchResultsHost = new();
    private readonly Border _filterCapsuleHost = new();
    private readonly Border _reindexHost = new();
    private readonly Border _inspectorHost = new();
    private readonly TextBlock _statsText;
    private readonly TextBlock _lodText;
    private readonly TextBlock _zoomText;

    private static readonly (double X, double Y, double R, double A)[] DustSeeds = BuildDustSeeds();

    public GalaxyView(OrchestratorStore store, Action onClose, Action<Guid> onJumpToRoom) : base(store)
    {
        _onClose = onClose;
        _onJumpToRoom = onJumpToRoom;

        _statsText = ViewKit.Caption(StatsLabel(), 11.5, FontWeights.Normal, "TextSecondaryBrush",
            monospacedDigits: true);
        _lodText = ViewKit.Caption(LodStageLabel(), 11.5, FontWeights.Medium, "TextPrimaryBrush");
        _zoomText = ViewKit.Caption(ZoomLabel(), 11, FontWeights.Medium, "TextPrimaryBrush", monospacedDigits: true);

        var root = new Grid();
        root.Children.Add(_backdrop);
        root.Children.Add(_canvas);
        Panel.SetZIndex(_canvas, 1);
        var top = TopChrome();
        root.Children.Add(top);
        Panel.SetZIndex(top, 2);
        var bottom = BottomChrome();
        root.Children.Add(bottom);
        Panel.SetZIndex(bottom, 2);
        root.Children.Add(_inspectorHost);
        _inspectorHost.VerticalAlignment = VerticalAlignment.Center;
        _inspectorHost.HorizontalAlignment = HorizontalAlignment.Right;
        Panel.SetZIndex(_inspectorHost, 3);
        Content = root;
        _canvas.Owner = this;

        WireCanvasInteraction();
        Loaded += (_, _) =>
        {
            _pixelsPerDip = VisualTreeHelper.GetDpi(this).PixelsPerDip;
            RebuildQuadtree();
            MaybeAutoReindex();
            AppMenu.AppAppearanceChanged += OnAppearanceChanged;
        };
        Unloaded += (_, _) => AppMenu.AppAppearanceChanged -= OnAppearanceChanged;
    }

    protected override bool RefreshesOn(string? propertyName) => propertyName is null
        || propertyName is nameof(OrchestratorStore.GalaxySnapshot)
            or nameof(OrchestratorStore.IsGalaxyRefreshing)
            or nameof(OrchestratorStore.Rooms);

    private void OnAppearanceChanged(AppAppearanceMode mode) => Update();

    private GalaxySnapshot Snapshot => Store.GalaxySnapshot;

    private bool IsReindexing => Store.IsGalaxyRefreshing;

    // MARK: - Top chrome (back + search + filter + reindex)

    private FrameworkElement TopChrome()
    {
        var stack = ViewKit.Column(10);

        var hud = ViewKit.Row(10);

        var backRow = ViewKit.Row(5);
        var backIcon = ViewKit.Icon("chevron.left", 11.5, "TextPrimaryBrush");
        backIcon.FontWeight = FontWeights.SemiBold;
        backRow.Children.Add(backIcon);
        backRow.Children.Add(ViewKit.Caption("返回群聊", 12.5, FontWeights.Medium, "TextPrimaryBrush"));
        var backButton = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(12, 0, 12, 0),
            Height = 32,
            Child = backRow,
            Cursor = Cursors.Hand,
            VerticalAlignment = VerticalAlignment.Center
        };
        backButton.MouseLeftButtonUp += (_, _) => _onClose();
        hud.Children.Add(backButton);

        hud.Children.Add(ShellKit.Spacer());
        hud.Children.Add(SearchCapsule());
        hud.Children.Add(ShellKit.Spacer());
        hud.Children.Add(FilterCapsule());
        hud.Children.Add(ReindexButton());

        stack.Children.Add(new Border { Padding = new Thickness(18, 14, 18, 0), Child = hud });
        stack.Children.Add(_searchResultsHost);

        return new Border { Child = stack, VerticalAlignment = VerticalAlignment.Top };
    }

    private FrameworkElement SearchCapsule()
    {
        var icon = ViewKit.Icon("magnifyingglass", 12, "TextSecondaryBrush");
        icon.FontWeight = FontWeights.Medium;

        var field = new TextBox
        {
            FontSize = 12.5,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            MinWidth = 260,
            MaxWidth = 380,
            VerticalAlignment = VerticalAlignment.Center,
            VerticalContentAlignment = VerticalAlignment.Center,
            CaretBrush = ViewKit.Brush("TextPrimaryBrush")
        };
        var placeholder = ViewKit.Caption("搜索全部历史记忆、任务与文档（关键词 + 语义 + 星轨关联）", 12.5,
            FontWeights.Normal, "TextTertiaryBrush");
        placeholder.IsHitTestVisible = false;

        var clear = ViewKit.IconButton("xmark.circle.fill", "清除搜索", 12, "TextTertiaryBrush", width: 20, height: 20);
        clear.Visibility = Visibility.Collapsed;
        clear.Click += (_, _) => field.Text = "";

        var row = ViewKit.Row(7);
        row.Children.Add(icon);
        var fieldHost = new Grid();
        fieldHost.Children.Add(placeholder);
        fieldHost.Children.Add(field);
        row.Children.Add(fieldHost);
        row.Children.Add(clear);

        var capsule = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(12, 0, 8, 0),
            Height = 32,
            Child = row,
            VerticalAlignment = VerticalAlignment.Center
        };

        field.TextChanged += (_, _) =>
        {
            _searchQuery = field.Text;
            placeholder.Visibility = _searchQuery.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            clear.Visibility = _searchQuery.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            RunDebouncedSearch(_searchQuery);
        };
        return capsule;
    }

    private FrameworkElement FilterCapsule()
    {
        var row = ViewKit.Row(6);
        var capsule = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(12, 0, 12, 0),
            Height = 32,
            Child = row,
            Cursor = Cursors.Hand,
            VerticalAlignment = VerticalAlignment.Center
        };
        ToolTipService.SetToolTip(capsule, "按星点类型筛选（全部 / 长期记忆 / 任务群 / 工作文档 / 共享 Skill）");
        capsule.MouseLeftButtonUp += (_, _) => OpenFilterPopup(capsule);
        _filterCapsuleHost.Child = capsule;
        return _filterCapsuleHost;
    }

    private void RefreshFilterCapsule()
    {
        if (_filterCapsuleHost.Child is not Border capsule || capsule.Child is not SpacedPanel row) return;
        row.Children.Clear();
        if (_activeKindFilter is { } active)
        {
            row.Children.Add(new Border
            {
                Width = 7,
                Height = 7,
                CornerRadius = new CornerRadius(3.5),
                Background = new SolidColorBrush(Icons.AccentColor(active.Accent())),
                VerticalAlignment = VerticalAlignment.Center
            });
            row.Children.Add(ViewKit.Caption(active.DisplayName(), 12, FontWeights.Medium, "TextPrimaryBrush"));
        }
        else
        {
            var icon = ViewKit.Icon("line.3.horizontal.decrease.circle", 11.5, "TextSecondaryBrush");
            icon.FontWeight = FontWeights.Medium;
            row.Children.Add(icon);
            row.Children.Add(ViewKit.Caption("全部类型", 12, FontWeights.Medium, "TextPrimaryBrush"));
        }
        var chevron = ViewKit.Icon("chevron.down", 9, "TextTertiaryBrush");
        chevron.FontWeight = FontWeights.SemiBold;
        row.Children.Add(chevron);
    }

    private void OpenFilterPopup(FrameworkElement anchor)
    {
        if (_filterPopup is { IsOpen: true })
        {
            _filterPopup.IsOpen = false;
            return;
        }
        var list = ViewKit.Column(0);
        list.Children.Add(FilterRow($"全部类型（{Snapshot.Nodes.Count}）", _activeKindFilter is null,
            () => SetKindFilter(null)));
        list.Children.Add(new Separator { Margin = new Thickness(4, 3, 4, 3) });
        foreach (var kind in Enum.GetValues<GalaxyNodeKind>())
        {
            var count = Snapshot.Nodes.Count(node => node.Kind == kind);
            var chosen = _activeKindFilter == kind;
            var title = $"{kind.DisplayName()} · {kind.BriefDescription()}（{count}）";
            list.Children.Add(FilterRow(title, chosen, () => SetKindFilter(kind)));
        }

        var content = new Border { Padding = new Thickness(4), MinWidth = 236, Child = list };
        _filterPopup = Popovers.Show(anchor, Popovers.Surface(content, new Thickness(0)));
        _filterPopup.Closed += (_, _) => _filterPopup = null;
    }

    private FrameworkElement FilterRow(string title, bool chosen, Action pick)
    {
        var label = ViewKit.Caption(chosen ? "✓ " + title : title, 12, FontWeights.Medium,
            chosen ? "AppleBlueBrush" : "TextPrimaryBrush");
        var row = new Border
        {
            Background = Brushes.Transparent,
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(8, 5, 8, 5),
            Cursor = Cursors.Hand,
            Child = label
        };
        row.MouseEnter += (_, _) => row.Background = ViewKit.Brush("SidebarRowHoverFillBrush");
        row.MouseLeave += (_, _) => row.Background = Brushes.Transparent;
        row.MouseLeftButtonUp += (_, _) =>
        {
            pick();
            if (_filterPopup is { IsOpen: true }) _filterPopup.IsOpen = false;
        };
        return row;
    }

    private void SetKindFilter(GalaxyNodeKind? kind)
    {
        _activeKindFilter = kind;
        RefreshFilterCapsule();
        _canvas.InvalidateVisual();
    }

    private FrameworkElement ReindexButton()
    {
        var button = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Width = 32,
            Height = 32,
            Cursor = Cursors.Hand,
            VerticalAlignment = VerticalAlignment.Center,
            Padding = new Thickness(0)
        };
        ToolTipService.SetToolTip(button, "重新扫描并更新本地 SQLite 混合索引");
        button.MouseLeftButtonUp += (_, _) => Store.RefreshGalaxyIndexInBackground();
        _reindexHost.Child = button;
        return _reindexHost;
    }

    private void RefreshReindexButton()
    {
        if (_reindexHost.Child is not Border button) return;
        if (IsReindexing)
        {
            var spinner = new SidebarRunningSpinner
            {
                Width = 14,
                Height = 14,
                VerticalAlignment = VerticalAlignment.Center,
                HorizontalAlignment = HorizontalAlignment.Center
            };
            button.Child = spinner;
        }
        else
        {
            var icon = ViewKit.Icon("arrow.clockwise", 12, "TextSecondaryBrush");
            icon.FontWeight = FontWeights.Medium;
            button.Child = icon;
        }
    }

    // MARK: - Bottom chrome (stats + LOD + zoom controls)

    private FrameworkElement BottomChrome()
    {
        var hud = ViewKit.Row(0);

        var stats = ViewKit.Row(8);
        stats.Children.Add(_statsText);
        stats.Children.Add(ViewKit.Caption("·", 11.5, FontWeights.Normal, "TextTertiaryBrush"));
        stats.Children.Add(_lodText);
        hud.Children.Add(new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(12, 0, 12, 0),
            Height = 30,
            Child = stats,
            VerticalAlignment = VerticalAlignment.Center
        });
        hud.Children.Add(ShellKit.Spacer());

        var zoomRow = ViewKit.Row(2);
        var minus = ViewKit.Icon("minus", 11.5, "TextSecondaryBrush");
        minus.FontWeight = FontWeights.SemiBold;
        var minusButton = new Border { Width = 28, Height = 28, Child = minus, Cursor = Cursors.Hand };
        minusButton.MouseLeftButtonUp += (_, _) =>
        {
            _zoom = Math.Max(0.35, _zoom / 1.35);
            _pinchStartZoom = _zoom;
            RefreshZoomLabel();
        };
        zoomRow.Children.Add(minusButton);

        _zoomText.Width = 42;
        _zoomText.TextAlignment = TextAlignment.Center;
        var resetButton = new Border { Width = 42, Height = 28, Child = _zoomText, Cursor = Cursors.Hand };
        ToolTipService.SetToolTip(resetButton, "重置居中视野");
        resetButton.MouseLeftButtonUp += (_, _) =>
        {
            _zoom = 1.0;
            _pinchStartZoom = 1.0;
            _panX = 0;
            _panY = 0;
            RefreshZoomLabel();
        };
        zoomRow.Children.Add(resetButton);

        var plus = ViewKit.Icon("plus", 11.5, "TextSecondaryBrush");
        plus.FontWeight = FontWeights.SemiBold;
        var plusButton = new Border { Width = 28, Height = 28, Child = plus, Cursor = Cursors.Hand };
        plusButton.MouseLeftButtonUp += (_, _) =>
        {
            _zoom = Math.Min(3.5, _zoom * 1.35);
            _pinchStartZoom = _zoom;
            RefreshZoomLabel();
        };
        zoomRow.Children.Add(plusButton);

        hud.Children.Add(new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(4, 0, 4, 0),
            Height = 30,
            Child = zoomRow,
            VerticalAlignment = VerticalAlignment.Center
        });

        return new Border
        {
            Padding = new Thickness(18, 0, 18, 16),
            Child = hud,
            VerticalAlignment = VerticalAlignment.Bottom
        };
    }

    // MARK: - Search results card

    private void RefreshSearchResults()
    {
        if (_searchQuery.Trim().Length == 0)
        {
            _searchResultsHost.Child = null;
            return;
        }
        var list = ViewKit.Column(4);
        if (_searchHits.Count == 0)
        {
            list.Children.Add(new Border
            {
                Padding = new Thickness(12),
                Child = ViewKit.Caption("未找到直接匹配的星点，可尝试更短关键词或点击右上角刷新索引。", 12,
                    FontWeights.Normal, "TextSecondaryBrush")
            });
        }
        else
        {
            foreach (var hit in _searchHits.Take(6))
            {
                list.Children.Add(SearchHitRow(hit));
            }
        }
        _searchResultsHost.Child = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCard"),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(6),
            MaxWidth = 520,
            HorizontalAlignment = HorizontalAlignment.Left,
            Child = list
        };
    }

    private FrameworkElement SearchHitRow(GalaxySearchHit hit)
    {
        var dot = new Border
        {
            Width = 7,
            Height = 7,
            CornerRadius = new CornerRadius(3.5),
            Background = new SolidColorBrush(KindColor(hit.Node.Kind)),
            VerticalAlignment = VerticalAlignment.Center
        };

        var titleRow = ViewKit.Row(6);
        titleRow.Children.Add(ViewKit.Caption(hit.Node.Title, 12.5, FontWeights.SemiBold, "TextPrimaryBrush"));
        titleRow.Children.Add(ViewKit.Caption(hit.Node.Kind.DisplayName(), 10, FontWeights.Normal, "TextTertiaryBrush"));

        var summary = ViewKit.Caption(hit.Node.Summary, 11, FontWeights.Normal, "TextSecondaryBrush");
        summary.TextTrimming = TextTrimming.CharacterEllipsis;
        var text = ViewKit.Column(1.5);
        text.Children.Add(titleRow);
        text.Children.Add(summary);
        var textHost = new Border { Child = text, HorizontalAlignment = HorizontalAlignment.Stretch };

        var badge = new Border
        {
            Background = new SolidColorBrush(WithAlpha(ViewKit.Color("AppleBlueBrush"), 0.12)),
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(7, 2.5, 7, 2.5),
            VerticalAlignment = VerticalAlignment.Center
        };
        badge.Child = ViewKit.Caption(hit.MatchSource, 10, FontWeights.Medium, "AppleBlueBrush");

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(dot, 0);
        Grid.SetColumn(textHost, 1);
        Grid.SetColumn(badge, 2);
        grid.Children.Add(dot);
        grid.Children.Add(textHost);
        grid.Children.Add(badge);

        var button = new Border
        {
            Background = Brushes.Transparent,
            Padding = new Thickness(10, 7, 10, 7),
            Cursor = Cursors.Hand,
            Child = grid
        };
        button.MouseEnter += (_, _) => button.Background = ViewKit.Brush("SidebarRowHoverFillBrush");
        button.MouseLeave += (_, _) => button.Background = Brushes.Transparent;
        button.MouseLeftButtonUp += (_, _) =>
        {
            var node = hit.Node;
            _searchQuery = "";
            _searchHits = [];
            RefreshSearchResults();
            FocusOnNode(node);
        };
        return button;
    }

    private void RunDebouncedSearch(string rawQuery)
    {
        var trimmed = rawQuery.Trim();
        _pendingSearch = trimmed.Length == 0 ? null : trimmed;
        if (_pendingSearch is null)
        {
            _searchDebounce?.Stop();
            _searchHits = [];
            RefreshSearchResults();
            return;
        }
        if (_searchDebounce is null)
        {
            _searchDebounce = new DispatcherTimer(DispatcherPriority.Background)
            {
                Interval = TimeSpan.FromMilliseconds(120)
            };
            _searchDebounce.Tick += (_, _) =>
            {
                _searchDebounce!.Stop();
                FireSearch(_pendingSearch!);
            };
        }
        _searchDebounce.Stop();
        _searchDebounce.Start();
    }

    private void FireSearch(string query)
    {
        var request = ++_searchRequest;
        _ = Task.Run(async () =>
        {
            List<GalaxySearchHit> hits;
            try { hits = await Store.Galaxy.SearchAsync(query, 8); }
            catch { return; }
            _ = Dispatcher.BeginInvoke(() =>
            {
                if (request != _searchRequest || _pendingSearch != query) return;
                _searchHits = hits;
                RefreshSearchResults();
            });
        });
    }

    // MARK: - Star inspector card

    private void RefreshInspector()
    {
        _inspectorHost.Child = _selectedNode is { } node ? StarInspectorCard(node) : null;
    }

    private FrameworkElement StarInspectorCard(GalaxyNode node)
    {
        var neighbors = ConnectedNeighbors(node);

        var stack = ViewKit.Column(12);

        var kindRow = ViewKit.Row(7);
        kindRow.Children.Add(new Border
        {
            Width = 8,
            Height = 8,
            CornerRadius = new CornerRadius(4),
            Background = new SolidColorBrush(KindColor(node.Kind)),
            VerticalAlignment = VerticalAlignment.Center
        });
        kindRow.Children.Add(ViewKit.Caption(node.Kind.DisplayName(), 11, FontWeights.Medium, "TextSecondaryBrush"));
        kindRow.Children.Add(ViewKit.Caption("·", 11, FontWeights.Normal, "TextTertiaryBrush"));
        var clusterLabel = ViewKit.Caption(node.ClusterLabel, 11, FontWeights.Normal, "TextTertiaryBrush");
        clusterLabel.TextTrimming = TextTrimming.CharacterEllipsis;
        kindRow.Children.Add(clusterLabel);
        var kindHost = new Border { Child = kindRow, HorizontalAlignment = HorizontalAlignment.Stretch };

        var closeIcon = ViewKit.Icon("xmark", 10, "TextSecondaryBrush");
        closeIcon.FontWeight = FontWeights.SemiBold;
        var closeButton = new Border
        {
            Width = 22,
            Height = 22,
            CornerRadius = new CornerRadius(11),
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            Child = closeIcon,
            Cursor = Cursors.Hand,
            VerticalAlignment = VerticalAlignment.Top
        };
        closeButton.MouseLeftButtonUp += (_, _) =>
        {
            _selectedNode = null;
            RefreshInspector();
            _canvas.InvalidateVisual();
        };

        var header = new Grid();
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(kindHost, 0);
        Grid.SetColumn(closeButton, 1);
        header.Children.Add(kindHost);
        header.Children.Add(closeButton);
        stack.Children.Add(header);

        stack.Children.Add(ViewKit.Body(node.Title, 15, FontWeights.SemiBold, "TextPrimaryBrush"));

        // `Text(summary).textSelection(.enabled)`
        var summaryText = new TextBox
        {
            Text = node.Summary,
            FontSize = 12.5,
            Foreground = ViewKit.Brush("TextSecondaryBrush"),
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            IsReadOnly = true,
            TextWrapping = TextWrapping.Wrap,
            IsTabStop = false,
            Cursor = Cursors.IBeam
        };
        stack.Children.Add(summaryText);

        if (neighbors.Count > 0)
        {
            var neighborSection = ViewKit.Column(6);
            neighborSection.Children.Add(ViewKit.Caption($"关联星轨（{neighbors.Count}）", 11, FontWeights.Medium,
                "TextTertiaryBrush"));
            var rows = new StackPanel();
            foreach (var (neighbor, relation) in neighbors.Take(8))
            {
                rows.Children.Add(NeighborRow(neighbor, relation));
            }
            neighborSection.Children.Add(new ScrollViewer
            {
                Content = rows,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                MaxHeight = 150
            });
            stack.Children.Add(neighborSection);
        }

        var buttons = ViewKit.Row(8);
        if (node.RoomId is { } roomIdText && Guid.TryParse(roomIdText, out var roomId))
        {
            var jumpLabel = ViewKit.Caption("跳回任务群", 12, FontWeights.Medium, "TextPrimaryBrush");
            jumpLabel.Foreground = Brushes.White;
            jumpLabel.TextAlignment = TextAlignment.Center;
            var jump = new Border
            {
                Background = ViewKit.Brush("UserBubbleBlueBrush"),
                CornerRadius = new CornerRadius(16),
                Padding = new Thickness(0, 7, 0, 7),
                Cursor = Cursors.Hand,
                Child = jumpLabel,
                HorizontalAlignment = HorizontalAlignment.Stretch
            };
            jump.MouseLeftButtonUp += (_, _) => _onJumpToRoom(roomId);
            buttons.Children.Add(jump);
        }

        if (node.FilePath is { } path)
        {
            var openLabel = ViewKit.Caption("打开原文件", 12, FontWeights.Medium, "TextPrimaryBrush");
            openLabel.TextAlignment = TextAlignment.Center;
            var open = new Border
            {
                Background = ViewKit.Brush("SubtlePillFillBrush"),
                CornerRadius = new CornerRadius(16),
                Padding = new Thickness(0, 7, 0, 7),
                Cursor = Cursors.Hand,
                Child = openLabel,
                HorizontalAlignment = HorizontalAlignment.Stretch
            };
            open.MouseLeftButtonUp += (_, _) =>
            {
                try { Process.Start(new ProcessStartInfo(path) { UseShellExecute = true }); }
                catch { }
            };
            buttons.Children.Add(open);
        }
        if (buttons.Children.Count > 0)
        {
            stack.Children.Add(new Border { Padding = new Thickness(0, 4, 0, 0), Child = buttons });
        }

        return new Border
        {
            Style = ViewKit.Resource<Style>("GlassCard"),
            CornerRadius = new CornerRadius(20),
            Padding = new Thickness(16),
            Width = 300,
            Child = stack
        };
    }

    private FrameworkElement NeighborRow(GalaxyNode neighbor, string relation)
    {
        var dot = new Border
        {
            Width = 6,
            Height = 6,
            CornerRadius = new CornerRadius(3),
            Background = new SolidColorBrush(KindColor(neighbor.Kind)),
            VerticalAlignment = VerticalAlignment.Center
        };
        var title = ViewKit.Caption(neighbor.Title, 12, FontWeights.Normal, "TextPrimaryBrush");
        title.TextTrimming = TextTrimming.CharacterEllipsis;
        var relationLabel = ViewKit.Caption(relation, 10, FontWeights.Normal, "TextTertiaryBrush");

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(dot, 0);
        Grid.SetColumn(title, 1);
        Grid.SetColumn(relationLabel, 2);
        grid.Children.Add(dot);
        grid.Children.Add(title);
        grid.Children.Add(relationLabel);

        var button = new Border
        {
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(8, 5, 8, 5),
            Cursor = Cursors.Hand,
            Child = grid
        };
        button.MouseLeftButtonUp += (_, _) => FocusOnNode(neighbor);
        return new Border { Padding = new Thickness(0, 2, 0, 2), Child = button };
    }

    // MARK: - Canvas interaction

    private void WireCanvasInteraction()
    {
        // The pinch (`MagnificationGesture`) becomes the mouse wheel on Windows.
        _canvas.MouseWheel += (_, args) =>
        {
            var factor = args.Delta > 0 ? 1.12 : 1.0 / 1.12;
            _zoom = Math.Min(3.6, Math.Max(0.32, _zoom * factor));
            _pinchStartZoom = _zoom;
            RefreshZoomLabel();
        };

        _canvas.MouseLeftButtonDown += (_, args) =>
        {
            _dragging = true;
            _dragMoved = false;
            _dragOrigin = args.GetPosition(_canvas);
            _dragStartPanX = _panX;
            _dragStartPanY = _panY;
            _canvas.CaptureMouse();
        };

        _canvas.MouseMove += (_, args) =>
        {
            var position = args.GetPosition(_canvas);
            if (_dragging)
            {
                _panX = _dragStartPanX + (position.X - _dragOrigin.X);
                _panY = _dragStartPanY + (position.Y - _dragOrigin.Y);
                if (Math.Abs(position.X - _dragOrigin.X) > 2 || Math.Abs(position.Y - _dragOrigin.Y) > 2)
                {
                    _dragMoved = true;
                }
                _canvas.InvalidateVisual();
                return;
            }
            var size = new Size(_canvas.ActualWidth, _canvas.ActualHeight);
            var hovered = HitTestNode(position, size)?.Id;
            if (hovered != _hoveredNodeId)
            {
                _hoveredNodeId = hovered;
                _canvas.InvalidateVisual();
            }
        };

        _canvas.MouseLeftButtonUp += (_, args) =>
        {
            if (_dragging)
            {
                _canvas.ReleaseMouseCapture();
                _dragging = false;
                if (_dragMoved) return;
            }
            var size = new Size(_canvas.ActualWidth, _canvas.ActualHeight);
            HandleCanvasTap(args.GetPosition(_canvas), size);
        };

        _canvas.MouseLeave += (_, _) =>
        {
            if (_hoveredNodeId is not null)
            {
                _hoveredNodeId = null;
                _canvas.InvalidateVisual();
            }
        };
    }

    private void HandleCanvasTap(Point location, Size size)
    {
        // In Macro LOD, tapping a cluster zooms into that nebula.
        if (Snapshot.Nodes.Count > 24 && _zoom < 0.65)
        {
            foreach (var cluster in Snapshot.Clusters)
            {
                var center = WorldToScreen(cluster.CenterX, cluster.CenterY, size);
                var distance = Math.Sqrt(Math.Pow(location.X - center.X, 2) + Math.Pow(location.Y - center.Y, 2));
                if (distance <= Math.Max(44.0, cluster.Radius * _zoom))
                {
                    _zoom = 1.25;
                    _pinchStartZoom = 1.25;
                    _panX = -cluster.CenterX * _zoom;
                    _panY = -cluster.CenterY * _zoom;
                    RefreshZoomLabel();
                    _canvas.InvalidateVisual();
                    return;
                }
            }
            return;
        }

        _selectedNode = HitTestNode(location, size);
        RefreshInspector();
        _canvas.InvalidateVisual();
    }

    private GalaxyNode? HitTestNode(Point location, Size size)
    {
        if (Snapshot.Nodes.Count > 24 && _zoom < 0.65) return null;
        var (worldX, worldY) = ScreenToWorld(location, size);
        var hitRadiusWorld = 24.0 / _zoom;
        var rect = new GalaxyQuadtree.Rect(worldX - hitRadiusWorld, worldY - hitRadiusWorld,
            worldX + hitRadiusWorld, worldY + hitRadiusWorld);
        var candidates = _quadtree?.Query(rect, 24) ?? Snapshot.Nodes.ToList();
        GalaxyNode? best = null;
        var bestDistance = 22.0;
        foreach (var node in candidates)
        {
            if (_activeKindFilter is { } filter && node.Kind != filter) continue;
            var point = WorldToScreen(node.PosX, node.PosY, size);
            var distance = Math.Sqrt(Math.Pow(location.X - point.X, 2) + Math.Pow(location.Y - point.Y, 2));
            if (!(distance < bestDistance)) continue;
            bestDistance = distance;
            best = node;
        }
        return best;
    }

    private void FocusOnNode(GalaxyNode node)
    {
        _selectedNode = node;
        _zoom = Math.Max(_zoom, 1.45);
        _pinchStartZoom = _zoom;
        _panX = -node.PosX * _zoom;
        _panY = -node.PosY * _zoom;
        RefreshZoomLabel();
        RefreshInspector();
        _canvas.InvalidateVisual();
    }

    private List<(GalaxyNode Node, string Relation)> ConnectedNeighbors(GalaxyNode node)
    {
        var map = _indexedNodes.Count == 0
            ? Snapshot.Nodes.GroupBy(candidate => candidate.Id).ToDictionary(group => group.Key, group => group.First())
            : _indexedNodes;
        var edges = _edgeIndex?.Incident(node.Id) ?? Snapshot.Edges.ToList();
        var result = new List<(GalaxyNode, string)>();
        foreach (var edge in edges)
        {
            if (edge.SourceId == node.Id && map.TryGetValue(edge.TargetId, out var target))
            {
                result.Add((target, edge.Relation));
            }
            else if (edge.TargetId == node.Id && map.TryGetValue(edge.SourceId, out var source))
            {
                result.Add((source, edge.Relation));
            }
        }
        return result;
    }

    // MARK: - Spatial index

    private void RebuildQuadtree()
    {
        var current = Snapshot;
        _quadtree = null;
        _edgeIndex = null;
        _indexedNodes = [];
        var nodes = current.Nodes.ToList();
        var edges = current.Edges.ToList();
        var requestId = ++_spatialRequest;
        _ = Task.Run(() =>
        {
            var tree = new GalaxyQuadtree(new GalaxyQuadtree.Rect(-5000, -5000, 5000, 5000), 24, nodes);
            var index = new GalaxyEdgeIndex(edges);
            var map = nodes.GroupBy(node => node.Id).ToDictionary(group => group.Key, group => group.First());
            if (requestId != _spatialRequest) return;
            _ = Dispatcher.BeginInvoke(() =>
            {
                if (requestId != _spatialRequest || Snapshot.IndexedAt != current.IndexedAt) return;
                _quadtree = tree;
                _edgeIndex = index;
                _indexedNodes = map;
                if (_selectedNode is { } selected && !Snapshot.Nodes.Any(node => node.Id == selected.Id))
                {
                    _selectedNode = null;
                    RefreshInspector();
                }
                _canvas.InvalidateVisual();
            });
        });
    }

    private void MaybeAutoReindex()
    {
        var indexedTaskCount = Snapshot.Nodes.Count(node => node.Kind == GalaxyNodeKind.Task);
        if (!IsReindexing && (Snapshot.Nodes.Count == 0 || indexedTaskCount != Store.Rooms.Count))
        {
            Store.RefreshGalaxyIndexInBackground();
        }
    }

    // MARK: - Labels

    private string StatsLabel() =>
        $"{Snapshot.Nodes.Count} 颗星 · {Snapshot.Edges.Count} 条星轨 · {Snapshot.Clusters.Count} 个星云";

    private string LodStageLabel()
    {
        if (Snapshot.Nodes.Count > 24 && _zoom < 0.65) return "远景 · 星云团视图";
        if (_zoom < 1.35) return "中景 · 主星与记忆";
        return "近景 · 全量文档星轨";
    }

    private string ZoomLabel() => $"{(int)(_zoom * 100)}%";

    private void RefreshZoomLabel()
    {
        _zoomText.Text = ZoomLabel();
        _canvas.InvalidateVisual();
    }

    // MARK: - Store sync

    protected override void Update()
    {
        var dark = ViewKit.IsDark;
        _backdrop.Background = dark
            ? NewGradient(FromRgb(0.055, 0.068, 0.105), FromRgb(0.075, 0.088, 0.130), FromRgb(0.045, 0.052, 0.082))
            : NewGradient(FromRgb(0.965, 0.973, 0.992), FromRgb(0.945, 0.955, 0.980), FromRgb(0.925, 0.938, 0.968));

        _statsText.Text = StatsLabel();
        _lodText.Text = LodStageLabel();
        _zoomText.Text = ZoomLabel();
        RefreshFilterCapsule();
        RefreshReindexButton();
        RefreshSearchResults();
        RefreshInspector();

        if (Snapshot.IndexedAt != _lastIndexedAt)
        {
            _lastIndexedAt = Snapshot.IndexedAt;
            RebuildQuadtree();
        }
        _canvas.InvalidateVisual();
    }

    private static Color FromRgb(double r, double g, double b) =>
        Color.FromRgb((byte)Math.Round(r * 255), (byte)Math.Round(g * 255), (byte)Math.Round(b * 255));

    private static LinearGradientBrush NewGradient(Color topLeading, Color middle, Color bottomTrailing) => new()
    {
        StartPoint = new Point(0, 0),
        EndPoint = new Point(1, 1),
        GradientStops =
        [
            new GradientStop(topLeading, 0),
            new GradientStop(middle, 0.5),
            new GradientStop(bottomTrailing, 1)
        ]
    };

    // MARK: - Rendering (the port of `drawGalaxy`)

    internal void RenderCanvas(DrawingContext context, Size size) => DrawGalaxy(context, size);

    private Point WorldToScreen(double worldX, double worldY, Size size) =>
        new(size.Width * 0.5 + _panX + worldX * _zoom, size.Height * 0.5 + _panY + worldY * _zoom);

    private (double X, double Y) ScreenToWorld(Point point, Size size) =>
        ((point.X - size.Width * 0.5 - _panX) / _zoom, (point.Y - size.Height * 0.5 - _panY) / _zoom);

    private Color KindColor(GalaxyNodeKind kind)
    {
        var dark = ViewKit.IsDark;
        return kind switch
        {
            GalaxyNodeKind.Memory => ViewKit.Color("UserBubbleBlueBrush"),
            GalaxyNodeKind.Task => ViewKit.Color("AppleGreenBrush"),
            GalaxyNodeKind.Doc => dark ? FromRgb(0.459, 0.451, 1.000) : FromRgb(0.345, 0.337, 0.839),
            _ => ViewKit.Color("AppleOrangeBrush")
        };
    }

    private Color ClusterColor(int index)
    {
        Color[] palette =
        [
            ViewKit.Color("AppleBlueBrush"),
            ViewKit.Color("AppleGreenBrush"),
            FromRgb(0.459, 0.451, 1.000),
            ViewKit.Color("AppleOrangeBrush"),
            FromRgb(0.749, 0.353, 0.949),
            FromRgb(0.20, 0.72, 0.85)
        ];
        return palette[Math.Abs(index) % palette.Length];
    }

    private void DrawGalaxy(DrawingContext context, Size size)
    {
        var dark = ViewKit.IsDark;

        // 1. Subtle ambient background dust (deterministic seeds).
        foreach (var (x, y, radius, alpha) in DustSeeds)
        {
            var dustColor = dark
                ? WithAlpha(Color.FromRgb(235, 235, 235), alpha * 0.65)
                : WithAlpha(FromRgb(0.30, 0.36, 0.50), alpha * 0.25);
            context.DrawEllipse(new SolidColorBrush(dustColor), null,
                new Point(x * size.Width, y * size.Height), radius, radius);
        }

        // 2. Soft topic nebulae clouds.
        var isMacroLod = Snapshot.Nodes.Count > 24 && _zoom < 0.65;
        foreach (var cluster in Snapshot.Clusters)
        {
            var center = WorldToScreen(cluster.CenterX, cluster.CenterY, size);
            var radius = Math.Max(36.0, cluster.Radius * _zoom);
            if (center.X + radius < -40 || center.X - radius > size.Width + 40
                || center.Y + radius < -40 || center.Y - radius > size.Height + 40)
            {
                continue;
            }
            var color = ClusterColor(cluster.ColorIndex);
            var opacity = isMacroLod ? (dark ? 0.26 : 0.16) : (dark ? 0.11 : 0.07);
            var brush = new RadialGradientBrush
            {
                Center = center,
                GradientOrigin = center,
                MappingMode = BrushMappingMode.Absolute,
                RadiusX = radius,
                RadiusY = radius,
                GradientStops =
                [
                    new GradientStop(WithAlpha(color, opacity), 0),
                    new GradientStop(WithAlpha(color, 0.0), 1)
                ]
            };
            context.DrawEllipse(brush, null, center, radius, radius);

            if (isMacroLod || _zoom < 1.15)
            {
                var titleText = isMacroLod ? $"{cluster.Label} ({cluster.NodeCount})" : cluster.Label;
                var labelColor = dark
                    ? WithAlpha(Colors.White, isMacroLod ? 0.88 : 0.34)
                    : WithAlpha(Color.FromRgb(26, 26, 26), isMacroLod ? 0.82 : 0.32);
                var labelPos = isMacroLod ? center : new Point(center.X, center.Y - radius * 0.72);
                DrawText(context, titleText, labelPos, isMacroLod ? 12.5 : 10.5,
                    isMacroLod ? FontWeights.SemiBold : FontWeights.Medium, labelColor);
            }
        }

        // At L0 Macro zoom with huge corpora, stop here.
        if (isMacroLod) return;

        // 3. Quadtree viewport culling.
        var topLeft = ScreenToWorld(new Point(-60, -60), size);
        var bottomRight = ScreenToWorld(new Point(size.Width + 60, size.Height + 60), size);
        var viewRect = new GalaxyQuadtree.Rect(
            Math.Min(topLeft.X, bottomRight.X), Math.Min(topLeft.Y, bottomRight.Y),
            Math.Max(topLeft.X, bottomRight.X), Math.Max(topLeft.Y, bottomRight.Y));
        var visibleNodes = _quadtree?.Query(viewRect, 190) ?? Snapshot.Nodes.Take(190).ToList();
        if (_activeKindFilter is { } filter)
        {
            visibleNodes = visibleNodes.Where(node => node.Kind == filter).ToList();
        }
        if (Snapshot.Nodes.Count > 80 && _zoom < 1.35)
        {
            var selectedId = _selectedNode?.Id;
            visibleNodes = visibleNodes
                .Where(node => node.Kind != GalaxyNodeKind.Doc || node.Importance >= 1.2 || node.Id == selectedId)
                .ToList();
        }

        var visibleMap = visibleNodes.ToDictionary(node => node.Id, node => node);
        var focusId = _hoveredNodeId ?? _selectedNode?.Id;
        var focusNeighbors = new HashSet<string>(StringComparer.Ordinal);
        if (focusId is { } id)
        {
            focusNeighbors.Add(id);
            foreach (var edge in _edgeIndex?.Incident(id) ?? Snapshot.Edges.ToList())
            {
                if (edge.SourceId == id) focusNeighbors.Add(edge.TargetId);
                if (edge.TargetId == id) focusNeighbors.Add(edge.SourceId);
            }
        }

        // 4. Constellation edges.
        foreach (var edge in _edgeIndex?.Visible(visibleMap.Keys.ToHashSet(StringComparer.Ordinal))
                 ?? Snapshot.Edges.ToList())
        {
            if (!visibleMap.TryGetValue(edge.SourceId, out var a) || !visibleMap.TryGetValue(edge.TargetId, out var b))
            {
                continue;
            }
            var pa = WorldToScreen(a.PosX, a.PosY, size);
            var pb = WorldToScreen(b.PosX, b.PosY, size);
            var isHighlighted = focusId is not null && (edge.SourceId == focusId || edge.TargetId == focusId);
            Pen pen;
            if (isHighlighted)
            {
                pen = new Pen(new SolidColorBrush(WithAlpha(KindColor(a.Kind), dark ? 0.78 : 0.65)), 1.5);
            }
            else
            {
                var alpha = focusId is null ? (dark ? 0.14 : 0.13) : (dark ? 0.05 : 0.045);
                var color = dark
                    ? WithAlpha(Color.FromRgb(217, 217, 217), alpha)
                    : WithAlpha(FromRgb(0.25, 0.30, 0.42), alpha);
                pen = new Pen(new SolidColorBrush(color), 0.75);
            }
            context.DrawLine(pen, pa, pb);
        }

        // 5. Knowledge stars and clean labels.
        var showAllLabels = visibleNodes.Count <= 42 || _zoom >= 1.30;
        foreach (var node in visibleNodes)
        {
            var point = WorldToScreen(node.PosX, node.PosY, size);
            var isFocus = node.Id == focusId;
            var isRelated = focusId is null || focusNeighbors.Contains(node.Id);
            var baseRadius = Math.Min(10.5,
                Math.Max(4.2, (4.2 + node.Importance * 2.1) * Math.Min(1.25, Math.Max(0.85, _zoom))));
            var radius = isFocus ? baseRadius + 2.0 : baseRadius;
            var color = KindColor(node.Kind);
            var dimAlpha = isRelated ? 1.0 : 0.24;

            var haloRadius = radius * (isFocus ? 3.2 : 2.1);
            var halo = new RadialGradientBrush
            {
                Center = point,
                GradientOrigin = point,
                MappingMode = BrushMappingMode.Absolute,
                RadiusX = haloRadius,
                RadiusY = haloRadius,
                GradientStops =
                [
                    new GradientStop(WithAlpha(color, (dark ? 0.45 : 0.28) * dimAlpha), 0),
                    new GradientStop(WithAlpha(color, 0.0), 1)
                ]
            };
            context.DrawEllipse(halo, null, point, haloRadius, haloRadius);

            context.DrawEllipse(new SolidColorBrush(WithAlpha(color, dimAlpha)), null, point, radius, radius);

            var specRadius = Math.Max(1.3, radius * 0.28);
            var specCenter = new Point(point.X - radius * 0.32 - specRadius * 0.5,
                point.Y - radius * 0.32 - specRadius * 0.5);
            context.DrawEllipse(new SolidColorBrush(WithAlpha(Colors.White, 0.85 * dimAlpha)), null, specCenter,
                specRadius, specRadius);

            if (isFocus || (isRelated && (showAllLabels || node.Importance >= 1.35)))
            {
                var textColor = dark
                    ? WithAlpha(Colors.White, isFocus ? 0.96 : 0.78 * dimAlpha)
                    : WithAlpha(Color.FromRgb(26, 26, 26), isFocus ? 0.94 : 0.78 * dimAlpha);
                DrawText(context, Text.Prefix(node.Title, 16), new Point(point.X, point.Y + radius + 11),
                    isFocus ? 12 : 11, isFocus ? FontWeights.SemiBold : FontWeights.Regular, textColor);
            }
        }
    }

    private void DrawText(DrawingContext context, string text, Point center, double size, FontWeight weight,
        Color color)
    {
        var family = (FontFamily)Application.Current.FindResource("AppFontFamily");
        var typeface = new Typeface(family, FontStyles.Normal, weight, FontStretches.Normal);
        var formatted = new FormattedText(text, CultureInfo.InvariantCulture, FlowDirection.LeftToRight, typeface,
            size, new SolidColorBrush(color), _pixelsPerDip);
        context.DrawText(formatted, new Point(center.X - formatted.WidthIncludingTrailingWhitespace / 2,
            center.Y - formatted.Height / 2));
    }

    private static Color WithAlpha(Color color, double opacity) =>
        Color.FromArgb((byte)Math.Round(opacity * 255), color.R, color.G, color.B);

    private static (double X, double Y, double R, double A)[] BuildDustSeeds()
    {
        var seeds = new List<(double, double, double, double)>();
        ulong s = 0x517CC1B727220A95;
        for (var index = 0; index < 180; index++)
        {
            var x = NextUnit(ref s);
            var y = NextUnit(ref s);
            var u1 = NextUnit(ref s);
            var u2 = NextUnit(ref s);
            seeds.Add((x, y, 0.7 + u1 * 1.4, 0.14 + u2 * 0.42));
        }
        return [.. seeds];
    }

    private static double NextUnit(ref ulong s)
    {
        s = unchecked(s * 6364136223846793005 + 1442695040888963407);
        return ((s >> 33) & 0x7FFFFFFF) / (double)0x7FFFFFFF;
    }

    /// The `Canvas { context, size in drawGalaxy(...) }` of the SwiftUI view.
    private sealed class GalaxyCanvas : FrameworkElement
    {
        internal GalaxyView? Owner { get; set; }

        protected override void OnRender(DrawingContext context)
        {
            base.OnRender(context);
            Owner?.RenderCanvas(context, new Size(ActualWidth, ActualHeight));
        }
    }
}
