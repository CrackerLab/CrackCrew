using System.Diagnostics;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// RoomOverviewInspectorView.swift — the slide-out task summary inspector (⌘I): goal/todo/consensus
/// overview, participating colleagues, deliverable artifacts and the input sources & galaxy links.
/// 100% local — the workspace brief and the related-room links load in the background.
/// </summary>
public sealed class RoomOverviewInspectorView : StoreView
{
    private readonly Guid _roomId;
    private readonly TaskRoom _room;
    private readonly Action _onClose;
    private readonly Action<Guid> _onJumpToRoom;
    private readonly Action _onShowCheckpoint;

    private (Guid RoomID, string? Brief, List<string> Files)? _workspaceData;
    private (Guid RoomID, List<(Guid RoomId, GalaxyNodeKind Kind)> Links)? _relatedData;
    private bool _showFullBrief;
    private bool _showAllColleagues;
    private bool _showAllArtifacts;
    private bool _showAllSources;
    private string _workspaceRevision = "";
    private string _relatedRevision = "";
    private int _workspaceRequest;
    private int _relatedRequest;

    public RoomOverviewInspectorView(OrchestratorStore store, TaskRoom room, Action onClose,
        Action<Guid> onJumpToRoom, Action onShowCheckpoint) : base(store)
    {
        _roomId = room.Id;
        _room = room;
        _onClose = onClose;
        _onJumpToRoom = onJumpToRoom;
        _onShowCheckpoint = onShowCheckpoint;
        Width = 300;
        ReloadWorkspaceSummary(room);
        ReloadRelatedRooms(room);
    }

    protected override bool RefreshesOn(string? propertyName) => propertyName is null
        || propertyName is not nameof(OrchestratorStore.ToastMessage);

    /// The live room for the captured id — the store replaces room snapshots, so never cache one.
    private TaskRoom? LiveRoom => Store.CurrentRoom is { } current && current.Id == _roomId ? current
        : Store.Rooms.FirstOrDefault(candidate => candidate.Id == _roomId);

    private string? WorkspaceBrief => _workspaceData is { } data && data.RoomID == _roomId ? data.Brief : null;

    private List<string> VisibleFiles => _workspaceData is { } data && data.RoomID == _roomId
        ? data.Files
        : [];

    // MARK: - Layout

    protected override void Update()
    {
        var room = LiveRoom;
        if (room is null)
        {
            Content = new Grid();
            return;
        }

        var stack = ViewKit.Column(0);

        var header = ViewKit.Row(8);
        var headerIcon = ViewKit.Icon("doc.text.magnifyingglass", 12.5, "AppleBlueBrush");
        headerIcon.FontWeight = FontWeights.SemiBold;
        header.Children.Add(headerIcon);
        header.Children.Add(ViewKit.Caption("任务摘要", 13, FontWeights.SemiBold, "TextPrimaryBrush"));
        header.Children.Add(Pill("⌘I", 10, FontWeights.Medium, "TextTertiaryBrush",
            ViewKit.Color("SubtlePillFillBrush"), 1.0, new Thickness(5.5, 1.5, 5.5, 1.5)));
        header.Children.Add(ShellKit.Spacer());
        var closeIcon = ViewKit.Icon("xmark", 10, "TextSecondaryBrush");
        closeIcon.FontWeight = FontWeights.SemiBold;
        var closeButton = new Border
        {
            Width = 22,
            Height = 22,
            CornerRadius = new CornerRadius(11),
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            Child = closeIcon,
            Cursor = Cursors.Hand
        };
        ToolTipService.SetToolTip(closeButton, "关闭任务摘要面板");
        closeButton.MouseLeftButtonUp += (_, _) => _onClose();
        header.Children.Add(closeButton);
        stack.Children.Add(new Border { Padding = new Thickness(14, 18, 14, 10), Child = header });
        stack.Children.Add(new Separator());

        var body = ViewKit.Column(12);
        body.Children.Add(OverviewSection(room));
        body.Children.Add(ColleaguesSection(room));
        body.Children.Add(ArtifactsSection(room));
        body.Children.Add(SourcesSection(room));
        stack.Children.Add(new ScrollViewer
        {
            Content = new Border { Padding = new Thickness(12), Child = body },
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto
        });

        var root = new Grid();
        root.Children.Add(new Border { Background = ViewKit.Brush("DetailCanvasBackgroundBrush"), Child = stack });
        // `.overlay(Rectangle().fill(hairline).frame(width: 0.5), alignment: .leading)`
        root.Children.Add(new Border
        {
            Width = 1,
            HorizontalAlignment = HorizontalAlignment.Left,
            Background = ViewKit.Brush("HairlineBrush")
        });
        Content = root;

        ReloadWorkspaceSummary(room);
        ReloadRelatedRooms(room);
    }

    // MARK: - 1. Goal, Todo & Consensus Overview

    private FrameworkElement OverviewSection(TaskRoom room)
    {
        var ctx = Store.CurrentRoomContextMetrics;
        var todos = room.Todos?.ToList() ?? [];
        var doneCount = todos.Count(item => item.Status == TodoItemStatus.Done);

        var content = ViewKit.Column(8);
        var title = ViewKit.Caption(room.Title, 13, FontWeights.SemiBold, "TextPrimaryBrush");
        title.TextWrapping = TextWrapping.Wrap;
        title.MaxHeight = 40;
        content.Children.Add(title);

        var badges = ViewKit.Row(6);
        badges.Children.Add(BadgePill(Store.PermissionMode.ShortTitle() + "沙盒", "AppleBlueBrush"));
        badges.Children.Add(BadgePill($"约 {ctx.FormattedTokens} tok", "TextSecondaryBrush"));
        badges.Children.Add(BadgePill($"{ctx.ActiveMessageCount} 轮", "TextSecondaryBrush"));
        content.Children.Add(badges);

        if (todos.Count > 0)
        {
            var progress = ViewKit.Column(4);
            var labelRow = ViewKit.Row(0);
            labelRow.Children.Add(ViewKit.Caption("进度板", 10.5, FontWeights.Medium, "TextSecondaryBrush"));
            labelRow.Children.Add(ShellKit.Spacer());
            labelRow.Children.Add(ViewKit.Caption($"{doneCount}/{todos.Count}", 10.5, FontWeights.SemiBold,
                doneCount == todos.Count ? "AppleGreenBrush" : "AppleBlueBrush", monospacedDigits: true));
            progress.Children.Add(labelRow);

            var ratio = todos.Count == 0 ? 0 : (double)doneCount / todos.Count;
            var allDone = doneCount == todos.Count;
            var bar = new Grid { Height = 4 };
            bar.ColumnDefinitions.Add(new ColumnDefinition
                { Width = new GridLength(Math.Max(ratio, doneCount > 0 ? 0.02 : 0), GridUnitType.Star) });
            bar.ColumnDefinitions.Add(new ColumnDefinition
                { Width = new GridLength(Math.Max(0, 1 - ratio), GridUnitType.Star) });
            var fill = new Border
            {
                Background = new SolidColorBrush(allDone ? ViewKit.Color("AppleGreenBrush") : ViewKit.Color("AppleBlueBrush")),
                CornerRadius = new CornerRadius(2, 0, 0, 2),
                HorizontalAlignment = HorizontalAlignment.Stretch
            };
            if (ratio <= 0) fill.Visibility = Visibility.Collapsed;
            Grid.SetColumn(fill, 0);
            bar.Children.Add(fill);
            var track = new Border
            {
                Background = ViewKit.Brush("SubtlePillFillBrush"),
                CornerRadius = new CornerRadius(0, 2, 2, 0)
            };
            Grid.SetColumn(track, 1);
            bar.Children.Add(track);
            // Rounded ends: overlay one capsule behind both halves.
            var behind = new Border
            {
                Background = ViewKit.Brush("SubtlePillFillBrush"),
                CornerRadius = new CornerRadius(2)
            };
            var barHost = new Grid();
            barHost.Children.Add(behind);
            barHost.Children.Add(bar);
            progress.Children.Add(new Border { Padding = new Thickness(0, 2, 0, 0), Child = barHost });

            content.Children.Add(new Border { Padding = new Thickness(0, 2, 0, 0), Child = progress });
        }

        var brief = WorkspaceBrief;
        if (!string.IsNullOrEmpty(brief))
        {
            var briefSection = ViewKit.Column(4);
            var toggleRow = ViewKit.Row(4);
            var chevron = ViewKit.Icon(_showFullBrief ? "chevron.down" : "chevron.right", 8.5, "TextSecondaryBrush");
            chevron.FontWeight = FontWeights.SemiBold;
            toggleRow.Children.Add(chevron);
            toggleRow.Children.Add(ViewKit.Caption("共识摘要（notes/BRIEF.md）", 10.5, FontWeights.Medium,
                "TextSecondaryBrush"));
            toggleRow.Children.Add(ShellKit.Spacer());
            var toggle = new Border
            {
                Background = Brushes.Transparent,
                Cursor = Cursors.Hand,
                Padding = new Thickness(0, 2, 0, 2),
                Child = toggleRow
            };
            toggle.MouseLeftButtonUp += (_, _) =>
            {
                _showFullBrief = !_showFullBrief;
                Update();
            };
            briefSection.Children.Add(toggle);

            // `Text(brief).textSelection(.enabled)` — a read-only borderless TextBox keeps selection.
            var briefText = new TextBox
            {
                Text = brief,
                FontSize = 11,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                Background = Brushes.Transparent,
                BorderThickness = new Thickness(0),
                IsReadOnly = true,
                TextWrapping = TextWrapping.Wrap,
                IsTabStop = false,
                Cursor = Cursors.IBeam
            };
            if (!_showFullBrief)
            {
                briefText.MaxHeight = 4 * 15;
                briefText.VerticalScrollBarVisibility = ScrollBarVisibility.Disabled;
            }
            briefSection.Children.Add(briefText);
            content.Children.Add(new Border { Padding = new Thickness(0, 3, 0, 0), Child = briefSection });
        }

        return InspectorCard("概览", "sparkles", content);
    }

    // MARK: - 2. Participating Colleagues

    private sealed record ColleagueStat(
        string Id, AgentConfig? Agent, string Name, string ModelLabel, int Turns,
        double DurationSeconds, int TotalTokens, double CacheHitRate, bool IsOrchestrator, bool IsBusy);

    private List<ColleagueStat> ColleagueStats(TaskRoom room)
    {
        var roomMessages = room.Messages.Where(message => message.SenderType == MessageSenderType.Agent).ToList();
        var roomUsage = Store.UsageEntries.Where(entry => entry.RoomId == room.Id).ToList();
        var messagesByAgent = roomMessages
            .Where(message => message.AgentId is not null)
            .GroupBy(message => message.AgentId!)
            .ToDictionary(group => group.Key, group => group.ToList());
        var usageByAgent = roomUsage
            .GroupBy(entry => entry.AgentId)
            .ToDictionary(group => group.Key, group => group.ToList());
        var activeOrchId = Store.ActiveOrchestrator?.Id;
        var roster = Store.MembersIn(room);

        var seen = new HashSet<string>(StringComparer.Ordinal);
        var seenIds = new List<string>();
        foreach (var message in roomMessages)
        {
            if (message.AgentId is { } agentId && seen.Add(agentId)) seenIds.Add(agentId);
        }
        foreach (var member in roster)
        {
            if (seen.Add(member.Id)) seenIds.Add(member.Id);
        }

        return seenIds.Select(agentId =>
        {
            var agent = Store.Agents.FirstOrDefault(candidate => candidate.Id == agentId);
            var messages = messagesByAgent.GetValueOrDefault(agentId) ?? [];
            var entries = usageByAgent.GetValueOrDefault(agentId) ?? [];
            var duration = messages.Sum(message => message.DurationSeconds ?? 0);
            var tokens = entries.Sum(entry => entry.Usage.EffectiveTotalTokens);
            var input = entries.Sum(entry => entry.Usage.InputTokens);
            var cached = entries.Sum(entry => entry.Usage.CacheReadTokens);
            var hitRate = input > 0 ? (double)cached / input : 0;

            var lastResolved = messages.LastOrDefault()?.ResolvedModel;
            var lastEffort = messages.LastOrDefault()?.ResolvedReasoningEffort;
            string modelLabel;
            if (!string.IsNullOrEmpty(lastResolved))
            {
                var baseLabel = ModelCatalogService.Shared.FriendlyLabel(lastResolved, agent?.Driver);
                modelLabel = !string.IsNullOrEmpty(lastEffort)
                    ? $"{baseLabel} · {ModelCatalogService.EffortShortBadge(lastEffort)}"
                    : baseLabel;
            }
            else if (agent is not null)
            {
                modelLabel = Store.EffectiveModelDisplay(agent).ShortLabel;
            }
            else
            {
                modelLabel = "默认模型";
            }

            return new ColleagueStat(
                agentId, agent,
                agent?.Name ?? messages.LastOrDefault()?.SenderName ?? agentId,
                modelLabel, messages.Count, duration, tokens, hitRate,
                agentId == activeOrchId,
                Store.RuntimeStates.GetValueOrDefault(agentId)?.IsBusy == true);
        }).ToList();
    }

    private FrameworkElement ColleaguesSection(TaskRoom room)
    {
        var allStats = ColleagueStats(room);
        var visibleStats = _showAllColleagues ? allStats : allStats.Take(3).ToList();
        var hiddenCount = Math.Max(0, allStats.Count - 3);

        var content = ViewKit.Column(7);
        foreach (var stat in visibleStats)
        {
            var avatar = new ModelBrandAvatarView(stat.Agent, stat.Name, 22)
            {
                VerticalAlignment = VerticalAlignment.Center
            };

            var nameRow = ViewKit.Row(5);
            nameRow.Children.Add(ViewKit.Caption(stat.Name, 12, FontWeights.Medium, "TextPrimaryBrush"));
            if (stat.IsOrchestrator)
            {
                nameRow.Children.Add(Pill("总控", 9, FontWeights.SemiBold, "AppleBlueBrush",
                    ViewKit.Color("AppleBlueBrush"), 0.13, new Thickness(4.5, 1, 4.5, 1)));
            }

            var modelLabel = ViewKit.Caption(stat.ModelLabel, 10, FontWeights.Normal, "TextTertiaryBrush");
            modelLabel.TextTrimming = TextTrimming.CharacterEllipsis;
            var text = ViewKit.Column(1.5);
            text.Children.Add(nameRow);
            text.Children.Add(modelLabel);
            var textHost = new Border { Child = text, HorizontalAlignment = HorizontalAlignment.Stretch };

            var right = ViewKit.Column(1.5);
            if (stat.Turns > 0)
            {
                right.Children.Add(ViewKit.Caption($"{stat.Turns} 轮 · {stat.DurationSeconds:0}s", 10.5,
                    FontWeights.Medium, "TextSecondaryBrush", monospacedDigits: true));
                if (stat.TotalTokens > 0)
                {
                    right.Children.Add(ViewKit.Caption(
                        $"{RoomSidebarView.FormatCompactTokens(stat.TotalTokens)} · 缓{Math.Round(stat.CacheHitRate * 100)}%",
                        9.5, FontWeights.Normal, "TextTertiaryBrush", monospacedDigits: true));
                }
            }
            else
            {
                right.Children.Add(ViewKit.Caption("待命", 10, FontWeights.Normal, "TextTertiaryBrush"));
            }

            var grid = new Grid();
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Grid.SetColumn(avatar, 0);
            grid.Children.Add(avatar);
            Grid.SetColumn(textHost, 1);
            grid.Children.Add(textHost);
            Grid.SetColumn(right, 2);
            grid.Children.Add(right);
            content.Children.Add(grid);
        }

        if (hiddenCount > 0)
        {
            content.Children.Add(ExpandToggle(_showAllColleagues, $"展开其余 {hiddenCount} 位同事", "收起同事列表",
                () => _showAllColleagues = !_showAllColleagues));
        }

        return InspectorCard($"参与同事（{allStats.Count}）", "person.2.fill", content);
    }

    // MARK: - 3. Deliverable Artifacts

    private sealed record ArtifactSummary(string FileName, string RelativePath, string? AuthorName, long? SizeBytes);

    private List<FileCardItem> AttachedSources(TaskRoom room)
    {
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var outCards = new List<FileCardItem>();
        foreach (var message in room.Messages.Where(message => message.SenderType == MessageSenderType.System))
        {
            foreach (var card in message.FileCards)
            {
                if (seen.Add(card.RelativePath)) outCards.Add(card);
            }
        }
        return outCards;
    }

    private List<ArtifactSummary> Artifacts(TaskRoom room, List<FileCardItem> sources)
    {
        var sourcePaths = sources.Select(card => card.RelativePath).ToHashSet(StringComparer.Ordinal);
        var byAuthor = new Dictionary<string, string?>(StringComparer.Ordinal);
        var orderedPaths = new List<string>();
        foreach (var message in room.Messages.AsEnumerable().Reverse())
        {
            if (message.SenderType != MessageSenderType.Agent) continue;
            foreach (var card in message.FileCards)
            {
                if (byAuthor.TryAdd(card.RelativePath, message.SenderName)) orderedPaths.Add(card.RelativePath);
            }
        }
        foreach (var path in VisibleFiles)
        {
            if (!byAuthor.ContainsKey(path) && !sourcePaths.Contains(path))
            {
                byAuthor[path] = null;
                orderedPaths.Add(path);
            }
        }
        return orderedPaths.Select(path => new ArtifactSummary(
            System.IO.Path.GetFileName(path), path,
            byAuthor.GetValueOrDefault(path),
            room.Messages.SelectMany(message => message.FileCards)
                .FirstOrDefault(card => card.RelativePath == path)?.SizeBytes)).ToList();
    }

    private FrameworkElement ArtifactsSection(TaskRoom room)
    {
        var sources = AttachedSources(room);
        var allArtifacts = Artifacts(room, sources);
        var visibleArtifacts = _showAllArtifacts ? allArtifacts : allArtifacts.Take(3).ToList();
        var hiddenCount = Math.Max(0, allArtifacts.Count - 3);

        var content = ViewKit.Column(5);
        if (allArtifacts.Count == 0)
        {
            content.Children.Add(ViewKit.Caption("当前目录还没有产出文件", 11, FontWeights.Normal, "TextTertiaryBrush"));
        }
        else
        {
            foreach (var item in visibleArtifacts)
            {
                var icon = ViewKit.Icon("doc.text", 11, "AppleBlueBrush");
                var name = ViewKit.Caption(item.FileName, 11.5, FontWeights.Medium, "TextPrimaryBrush");
                name.TextTrimming = TextTrimming.CharacterEllipsis;
                var text = ViewKit.Column(1);
                text.Children.Add(name);
                if (item.AuthorName is { } author)
                {
                    text.Children.Add(ViewKit.Caption($"由 {author} 更新", 9.5, FontWeights.Normal, "TextTertiaryBrush"));
                }
                var textHost = new Border { Child = text, HorizontalAlignment = HorizontalAlignment.Stretch };
                var arrow = ViewKit.Icon("arrow.up.right", 9.5, "TextTertiaryBrush");
                arrow.FontWeight = FontWeights.SemiBold;
                arrow.VerticalAlignment = VerticalAlignment.Center;

                var row = ViewKit.Row(7);
                icon.VerticalAlignment = VerticalAlignment.Center;
                row.Children.Add(icon);
                row.Children.Add(textHost);
                row.Children.Add(arrow);

                var grid = new Grid();
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                Grid.SetColumn(icon, 0);
                Grid.SetColumn(textHost, 1);
                Grid.SetColumn(arrow, 2);
                grid.Children.Add(icon);
                grid.Children.Add(textHost);
                grid.Children.Add(arrow);

                var button = new Border
                {
                    Background = new SolidColorBrush(WithAlpha(ViewKit.Color("SubtlePillFillBrush"), 0.65)),
                    CornerRadius = new CornerRadius(8),
                    Padding = new Thickness(8, 5, 8, 5),
                    Cursor = Cursors.Hand,
                    Child = grid
                };
                var relativePath = item.RelativePath;
                button.MouseLeftButtonUp += (_, _) =>
                {
                    var directory = Store.Workspace.RoomDirectory(room);
                    var fullPath = Paths.Append(directory, relativePath);
                    try
                    {
                        Process.Start(new ProcessStartInfo(fullPath) { UseShellExecute = true });
                    }
                    catch { }
                };
                content.Children.Add(button);
            }

            if (hiddenCount > 0)
            {
                content.Children.Add(ExpandToggle(_showAllArtifacts, $"展开其余 {hiddenCount} 个文件", "收起文件列表",
                    () => _showAllArtifacts = !_showAllArtifacts));
            }

            var footer = ViewKit.Row(0);
            var openFolder = ViewKit.Caption("在访达中打开目录", 10.5, FontWeights.Medium, "AppleBlueBrush");
            openFolder.Cursor = Cursors.Hand;
            openFolder.MouseLeftButtonUp += (_, _) => Store.OpenCurrentRoomFolder();
            footer.Children.Add(openFolder);
            footer.Children.Add(ShellKit.Spacer());

            if (Store.CanUndoCurrentRoom)
            {
                var undoRow = ViewKit.Row(3);
                undoRow.Children.Add(ViewKit.Caption(Store.IsUndoingInCurrentRoom ? "回退中…" : "检查点回退", 10.5,
                    FontWeights.Medium, "AppleOrangeBrush"));
                var chevron = ViewKit.Icon("chevron.right", 8, "AppleOrangeBrush");
                chevron.FontWeight = FontWeights.SemiBold;
                undoRow.Children.Add(chevron);
                if (!Store.IsUndoingInCurrentRoom)
                {
                    var undoButton = new Border
                    {
                        Background = Brushes.Transparent,
                        Cursor = Cursors.Hand,
                        Child = undoRow
                    };
                    undoButton.MouseLeftButtonUp += (_, _) => _onShowCheckpoint();
                    footer.Children.Add(undoButton);
                }
                else
                {
                    footer.Children.Add(undoRow);
                }
            }
            var footerHost = new Border { Padding = new Thickness(0, 4, 0, 0), Child = footer };
            content.Children.Add(footerHost);
        }

        return InspectorCard($"工作区产出（{allArtifacts.Count}）", "doc.on.doc.fill", content);
    }

    // MARK: - 4. Input Sources & Galaxy RAG Links

    private List<(Guid Id, string Title, string KindLabel)> RelatedGalaxyRooms(TaskRoom room)
    {
        if (_relatedData is not { } data || data.RoomID != room.Id) return [];
        return data.Links.Select(link => Store.Rooms.FirstOrDefault(roomCandidate => roomCandidate.Id == link.RoomId)
                is { } target
                ? (link.RoomId, target.Title, link.Kind.DisplayName())
                : ((Guid, string, string)?)null)
            .OfType<(Guid, string, string)>()
            .ToList();
    }

    private FrameworkElement SourcesSection(TaskRoom room)
    {
        var allSources = AttachedSources(room);
        var related = RelatedGalaxyRooms(room);
        var visibleSources = _showAllSources ? allSources : allSources.Take(3).ToList();
        var hiddenSourceCount = Math.Max(0, allSources.Count - 3);

        var content = ViewKit.Column(8);
        if (allSources.Count == 0 && related.Count == 0)
        {
            content.Children.Add(ViewKit.Body("拖入参考文件或跨群召回历史记忆后，来源会集中展示在这里。", 11,
                FontWeights.Normal, "TextTertiaryBrush"));
        }
        else
        {
            if (allSources.Count > 0)
            {
                content.Children.Add(ViewKit.Caption($"参考输入（{allSources.Count}）", 10.5, FontWeights.Medium,
                    "TextSecondaryBrush"));
                foreach (var card in visibleSources)
                {
                    var clip = ViewKit.Icon("paperclip", 10, "TextTertiaryBrush");
                    var name = ViewKit.Caption(card.FileName, 11, FontWeights.Normal, "TextPrimaryBrush");
                    name.TextTrimming = TextTrimming.CharacterEllipsis;
                    var row = ViewKit.Row(6);
                    row.Children.Add(clip);
                    row.Children.Add(name);
                    row.Children.Add(ShellKit.Spacer());
                    var button = new Border
                    {
                        Background = Brushes.Transparent,
                        Cursor = Cursors.Hand,
                        Child = row
                    };
                    var captured = card;
                    button.MouseLeftButtonUp += (_, _) => Store.OpenFileCard(captured);
                    content.Children.Add(button);
                }
                if (hiddenSourceCount > 0)
                {
                    content.Children.Add(ExpandToggle(_showAllSources, $"展开其余 {hiddenSourceCount} 个参考文件",
                        "收起参考文件", () => _showAllSources = !_showAllSources));
                }
            }

            if (related.Count > 0)
            {
                var relatedTitle = ViewKit.Caption("银河关联任务", 10.5, FontWeights.Medium, "TextSecondaryBrush");
                relatedTitle.Margin = new Thickness(0, allSources.Count == 0 ? 0 : 4, 0, 0);
                content.Children.Add(relatedTitle);
                foreach (var link in related)
                {
                    var sparkle = ViewKit.Icon("sparkles", 10, "AppleBlueBrush");
                    var title = ViewKit.Caption(link.Title, 11, FontWeights.Normal, "TextPrimaryBrush");
                    title.TextTrimming = TextTrimming.CharacterEllipsis;
                    var chevron = ViewKit.Icon("chevron.right", 9, "TextTertiaryBrush");
                    var row = ViewKit.Row(6);
                    row.Children.Add(sparkle);
                    row.Children.Add(title);
                    row.Children.Add(ShellKit.Spacer());
                    row.Children.Add(chevron);
                    var button = new Border
                    {
                        Background = Brushes.Transparent,
                        Padding = new Thickness(0, 2, 0, 2),
                        Cursor = Cursors.Hand,
                        Child = row
                    };
                    var linkId = link.Id;
                    button.MouseLeftButtonUp += (_, _) => _onJumpToRoom(linkId);
                    content.Children.Add(button);
                }
            }
        }

        return InspectorCard("来源与关联记忆", "link", content);
    }

    // MARK: - Helpers

    private FrameworkElement InspectorCard(string title, string icon, FrameworkElement content)
    {
        var stack = ViewKit.Column(8);
        var header = ViewKit.Row(5);
        var iconElement = ViewKit.Icon(icon, 10.5, "TextSecondaryBrush");
        iconElement.FontWeight = FontWeights.SemiBold;
        header.Children.Add(iconElement);
        header.Children.Add(ViewKit.Caption(title, 11.5, FontWeights.SemiBold, "TextSecondaryBrush"));
        stack.Children.Add(header);
        stack.Children.Add(content);
        return new Border
        {
            Style = ViewKit.Resource<Style>("ChatSurface"),
            CornerRadius = new CornerRadius(13),
            Padding = new Thickness(11),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Child = stack
        };
    }

    private FrameworkElement ExpandToggle(bool isExpanded, string collapsedLabel, string expandedLabel, Action toggle)
    {
        var label = ViewKit.Caption(isExpanded ? expandedLabel : collapsedLabel, 10.5, FontWeights.Medium,
            "TextSecondaryBrush");
        var chevron = ViewKit.Icon(isExpanded ? "chevron.up" : "chevron.down", 8.5, "TextSecondaryBrush");
        chevron.FontWeight = FontWeights.SemiBold;
        var row = ViewKit.Row(4);
        row.HorizontalAlignment = HorizontalAlignment.Center;
        row.Children.Add(label);
        row.Children.Add(chevron);
        var button = new Border
        {
            Background = new SolidColorBrush(WithAlpha(ViewKit.Color("SubtlePillFillBrush"), 0.55)),
            CornerRadius = new CornerRadius(7),
            Padding = new Thickness(0, 5, 0, 5),
            Margin = new Thickness(0, 2, 0, 0),
            Cursor = Cursors.Hand,
            Child = row
        };
        button.MouseLeftButtonUp += (_, _) =>
        {
            toggle();
            Update();
        };
        return button;
    }

    private FrameworkElement BadgePill(string text, string tintKey)
    {
        var pill = new Border
        {
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(6.5, 2, 6.5, 2)
        };
        var label = ViewKit.Caption(text, 10, FontWeights.Medium, "TextPrimaryBrush");
        label.Foreground = ViewKit.Brush(tintKey);
        pill.Child = label;
        return pill;
    }

    private FrameworkElement Pill(string text, double size, FontWeight weight, string brushKey, Color fill,
        double fillOpacity, Thickness padding)
    {
        var pill = new Border
        {
            Background = new SolidColorBrush(WithAlpha(fill, fillOpacity)),
            CornerRadius = new CornerRadius(9),
            Padding = padding,
            VerticalAlignment = VerticalAlignment.Center
        };
        pill.Child = ViewKit.Caption(text, size, weight, brushKey);
        return pill;
    }

    // MARK: - Background loads (.task(id:))

    private void ReloadWorkspaceSummary(TaskRoom room)
    {
        var revision = $"{room.Id:N}-{room.Messages.Count}-{room.UpdatedAt.UtcTicks}";
        if (revision == _workspaceRevision) return;
        _workspaceRevision = revision;
        var requestId = ++_workspaceRequest;
        _ = Task.Run(async () =>
        {
            string? brief = null;
            try { brief = await Store.Workspace.ReadWorkspaceBriefAsync(room, 1200); }
            catch { }
            List<string> files = [];
            try { files = await Store.Workspace.ListVisibleFilesAsync(room); }
            catch { }
            if (requestId != _workspaceRequest) return;
            _ = Dispatcher.BeginInvoke(() =>
            {
                if (requestId != _workspaceRequest) return;
                _workspaceData = (room.Id, brief, files);
                Update();
            });
        });
    }

    private void ReloadRelatedRooms(TaskRoom room)
    {
        var revision = $"{room.Id:N}-{Store.GalaxySnapshot.IndexedAt.UtcTicks}";
        if (revision == _relatedRevision) return;
        _relatedRevision = revision;
        var requestId = ++_relatedRequest;
        _ = Task.Run(async () =>
        {
            List<(Guid RoomId, GalaxyNodeKind Kind)> links;
            try { links = await Store.Galaxy.RelatedRoomsAsync(room.Id); }
            catch { return; }
            if (requestId != _relatedRequest) return;
            _ = Dispatcher.BeginInvoke(() =>
            {
                if (requestId != _relatedRequest) return;
                _relatedData = (room.Id, links);
                Update();
            });
        });
    }

    private static Color WithAlpha(Color color, double opacity) =>
        Color.FromArgb((byte)Math.Round(opacity * 255), color.R, color.G, color.B);
}
