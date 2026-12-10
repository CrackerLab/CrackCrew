using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// MessageComposerView.swift — the floating bottom composer: the implicit context-compression pill,
/// the @mention popup (arrow keys / Tab / Esc / Enter exactly like the Swift key handlers), the
/// paperclip file attach, the stop button while anyone is running, the Safe/Auto/Turbo pill with the
/// permission popover, and the round send button.
/// </summary>
public sealed class MessageComposerView : StoreView
{
    private readonly Binding<string> _inputText;
    private readonly Binding<int> _mentionSelectedIndex;
    private readonly Binding<string?> _mentionDismissedAtText;
    private readonly Binding<bool> _showPermissionPopover;
    private readonly string _activeOrchestratorName;

    private readonly TextBox _field;
    private readonly TextBlock _placeholder;
    private readonly FrameworkElement _attachButton;
    private readonly Grid _fieldHost;
    private readonly ContentControl _mentionHost = new() { Focusable = false };
    private readonly ContentControl _contextHost = new() { Focusable = false };

    // The pieces that follow the store; refreshed in place.
    private readonly Border _stopPill;
    private readonly Border _permissionPill;
    private readonly TextBlock _permissionIcon;
    private readonly TextBlock _permissionTitle;
    private readonly TextBlock _permissionChevron;
    private readonly Border _sendCircle;
    private readonly TextBlock _sendIcon;
    private readonly Button _permissionButton;
    private readonly Button _sendButton;
    private Popup? _permissionPopup;

    public MessageComposerView(OrchestratorStore store, Binding<string> inputText, Binding<int> mentionSelectedIndex,
        Binding<string?> mentionDismissedAtText, Binding<bool> showPermissionPopover, string activeOrchestratorName)
        : base(store)
    {
        _inputText = inputText;
        _mentionSelectedIndex = mentionSelectedIndex;
        _mentionDismissedAtText = mentionDismissedAtText;
        _showPermissionPopover = showPermissionPopover;
        _activeOrchestratorName = activeOrchestratorName;

        _field = new TextBox
        {
            Style = ViewKit.Resource<Style>("ComposerBox"),
            FontSize = 13.5,
            AcceptsReturn = true,
            MaxHeight = 118, // lineLimit(1...6) at 13.5pt
            VerticalAlignment = VerticalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Center,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Text = _inputText.Value
        };
        _field.TextChanged += (_, _) =>
        {
            if (_field.Text != _inputText.Value) _inputText.Value = _field.Text;
        };
        _field.PreviewKeyDown += OnFieldKey;

        _placeholder = new TextBlock
        {
            Text = $"给总控 {activeOrchestratorName} 发消息，或键入 @ 指定协作",
            FontSize = 13.5,
            Foreground = ViewKit.Brush("TextTertiaryBrush"),
            Margin = new Thickness(11, 0, 11, 0),
            VerticalAlignment = VerticalAlignment.Center,
            IsHitTestVisible = false
        };

        _fieldHost = new Grid();
        _fieldHost.Children.Add(_field);
        _fieldHost.Children.Add(_placeholder);

        _attachButton = BuildAttachButton();

        var stopContent = ViewKit.Row(4);
        stopContent.Children.Add(ViewKit.Icon("stop.fill", 9, "AppleRedBrush"));
        stopContent.Children.Add(ViewKit.Caption("停止", 11.5, FontWeights.Medium, "AppleRedBrush"));
        _stopPill = new Border
        {
            Background = new SolidColorBrush(WithAlpha(ViewKit.Color("AppleRedBrush"), 0.14)),
            BorderBrush = new SolidColorBrush(WithAlpha(ViewKit.Color("AppleRedBrush"), 0.26)),
            BorderThickness = new Thickness(0.5),
            CornerRadius = new CornerRadius(999),
            Padding = new Thickness(11, 6, 11, 6),
            Child = stopContent
        };
        var stopButton = PlainButton.Make(_stopPill, 999, () => Store.StopCurrentRoomRuns(), automationName: "停止");
        stopButton.VerticalAlignment = VerticalAlignment.Bottom;

        _permissionIcon = ViewKit.Icon(Store.PermissionMode.IconName(), 10.5, PermissionModePopover.Tint(Store.PermissionMode));
        _permissionTitle = ViewKit.Caption(Store.PermissionMode.ShortTitle(), 11, FontWeights.Medium,
            PermissionModePopover.Tint(Store.PermissionMode));
        _permissionChevron = ViewKit.Icon("chevron.down", 8, PermissionModePopover.Tint(Store.PermissionMode));
        _permissionChevron.Opacity = 0.65;
        var permissionContent = ViewKit.Row(4);
        permissionContent.Children.Add(_permissionIcon);
        permissionContent.Children.Add(_permissionTitle);
        permissionContent.Children.Add(_permissionChevron);
        permissionContent.VerticalAlignment = VerticalAlignment.Center;
        _permissionPill = new Border
        {
            CornerRadius = new CornerRadius(999),
            Padding = new Thickness(9, 0, 9, 0),
            Height = 28,
            Child = permissionContent
        };
        _permissionButton = PlainButton.Make(_permissionPill, 999,
            () => _showPermissionPopover.Value = !_showPermissionPopover.Value,
            automationName: $"执行权限：{Store.PermissionMode.ShortTitle()}",
            toolTip: $"切换执行权限与安全沙盒（{Store.PermissionMode.BadgeSubtitle()}）");
        _permissionButton.VerticalAlignment = VerticalAlignment.Bottom;
        _permissionButton.Margin = new Thickness(0, 0, 0, 2);

        _sendIcon = ViewKit.Icon("arrow.up", 13, "TextTertiaryBrush");
        _sendCircle = new Border
        {
            Width = 30,
            Height = 30,
            CornerRadius = new CornerRadius(15),
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            Child = _sendIcon
        };
        _sendButton = PlainButton.Make(_sendCircle, 15, SubmitInput, automationName: "发送");
        _sendButton.VerticalAlignment = VerticalAlignment.Bottom;
        _sendButton.Margin = new Thickness(0, 0, 0, 1);

        // HStack(alignment: .bottom) — the TextField takes the flexible middle; a Grid with a star
        // column is the exact WPF counterpart (SpacedPanel only stretches explicit spacers).
        var inputRow = new Grid();
        inputRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        inputRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        inputRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        inputRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        inputRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(_attachButton, 0);
        inputRow.Children.Add(_attachButton);
        Grid.SetColumn(_fieldHost, 1);
        inputRow.Children.Add(_fieldHost);
        Grid.SetColumn(stopButton, 2);
        inputRow.Children.Add(stopButton);
        Grid.SetColumn(_permissionButton, 3);
        inputRow.Children.Add(_permissionButton);
        Grid.SetColumn(_sendButton, 4);
        inputRow.Children.Add(_sendButton);
        stopButton.Margin = new Thickness(8, 0, 0, 0);
        _permissionButton.Margin = new Thickness(8, 0, 0, 2);
        _sendButton.Margin = new Thickness(8, 0, 0, 1);

        var inputCard = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCard"),
            CornerRadius = new CornerRadius(24),
            Padding = new Thickness(12, 6, 12, 6),
            Child = inputRow
        };

        var column = ViewKit.Column(8);
        column.Children.Add(_contextHost);
        column.Children.Add(_mentionHost);
        column.Children.Add(inputCard);
        Content = column;

        _inputText.Changed += OnInputChanged;
        _showPermissionPopover.Changed += OnShowPermissionPopoverChanged;
        // The window-lifetime bindings outlive this composer across rebuilds — without this, every
        // rebuild stacks another handler (ghost popovers, stale text writes, N live composers).
        Unloaded += (_, _) =>
        {
            _inputText.Changed -= OnInputChanged;
            _showPermissionPopover.Changed -= OnShowPermissionPopoverChanged;
            ClosePermissionPopup();
        };
    }

    private string TrimmedInput => _inputText.Value.Trim();

    // MARK: - Mention matching

    private string? ActiveMentionQuery
    {
        get
        {
            var text = _inputText.Value;
            if (_mentionDismissedAtText.Value == text) return null;
            var atIdx = text.LastIndexOf('@');
            if (atIdx < 0) return null;
            var after = text[(atIdx + 1)..];
            if (after.Contains(' ') || after.Contains('\n')) return null;
            if (atIdx > 0)
            {
                var previous = text[atIdx - 1];
                // Only ignore ASCII alphanumeric prefixes (e.g. email@domain.com); allow CJK like "让@".
                if (previous < 128 && char.IsAsciiLetterOrDigit(previous)) return null;
            }
            return after.ToLowerInvariant();
        }
    }

    private List<AgentConfig> MentionCandidates
    {
        get
        {
            var query = ActiveMentionQuery;
            if (query is null) return [];
            var roomCrew = Store.CurrentRoomMembers;
            if (query.Length == 0) return roomCrew;
            return roomCrew.Where(agent =>
                agent.Handle.ToLowerInvariant().Contains(query) ||
                agent.Name.ToLowerInvariant().Contains(query)).ToList();
        }
    }

    // MARK: - Skeleton pieces

    private FrameworkElement BuildAttachButton()
    {
        var icon = ViewKit.Icon("paperclip", 14, "TextSecondaryBrush");
        return PlainButton.Make(icon, 16, PickFilesToAttach,
            automationName: "添加参考文件",
            toolTip: "添加参考文件到当前任务共享区",
            padding: new Thickness(0, 6, 0, 6));
    }

    // MARK: - Store-driven refresh

    protected override void Update() => RefreshDynamic();

    private void OnInputChanged()
    {
        // `.onChange(of: inputText)` — a fresh keystroke un-dismisses the popup and clamps the index.
        if (_field.Text != _inputText.Value)
        {
            _field.Text = _inputText.Value;
            _field.CaretIndex = _field.Text.Length;
        }
        if (_mentionDismissedAtText.Value != _inputText.Value)
        {
            _mentionDismissedAtText.Value = null;
        }
        if (_mentionSelectedIndex.Value >= MentionCandidates.Count)
        {
            _mentionSelectedIndex.Value = 0;
        }
        RefreshDynamic();
    }

    private void RefreshDynamic()
    {
        var metrics = Store.CurrentRoomContextMetrics;
        var showContextPill = metrics.ShouldSurfaceHint || Store.IsCompressingContext;
        var candidates = MentionCandidates;

        RefreshContextPill(showContextPill, metrics);
        RefreshMentionPopup(candidates);

        _stopPill.Visibility = Store.AnyAgentBusyInCurrentRoom ? Visibility.Visible : Visibility.Collapsed;

        var mode = Store.PermissionMode;
        var tint = PermissionModePopover.Tint(mode);
        var tintBrush = ViewKit.Brush(tint);
        _permissionIcon.Text = Icons.Glyph(mode.IconName());
        _permissionIcon.Foreground = tintBrush;
        _permissionTitle.Text = mode.ShortTitle();
        _permissionTitle.Foreground = tintBrush;
        _permissionChevron.Foreground = tintBrush;
        _permissionPill.Background = mode == ExecutionPermissionMode.Turbo
            ? new SolidColorBrush(WithAlpha(ViewKit.Color("AppleOrangeBrush"), ViewKit.IsDark ? 0.16 : 0.12))
            : ViewKit.Brush("SubtlePillFillBrush");
        _permissionButton.ToolTip = $"切换执行权限与安全沙盒（{mode.BadgeSubtitle()}）";
        System.Windows.Automation.AutomationProperties.SetName(_permissionButton, $"执行权限：{mode.ShortTitle()}");

        var isEmpty = TrimmedInput.Length == 0;
        _sendButton.IsEnabled = !isEmpty;
        _sendCircle.Background = isEmpty ? ViewKit.Brush("SubtlePillFillBrush") : ViewKit.Brush("UserBubbleBlueBrush");
        _sendIcon.Foreground = isEmpty ? ViewKit.Brush("TextTertiaryBrush") : Brushes.White;

        _placeholder.Visibility = _inputText.Value.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void RefreshContextPill(bool show, RoomContextMetrics metrics)
    {
        if (!show || MentionCandidates.Count > 0)
        {
            _contextHost.Content = null;
            _contextHost.Visibility = Visibility.Collapsed;
            return;
        }
        _contextHost.Visibility = Visibility.Visible;

        var row = ViewKit.Row(6);
        if (Store.IsCompressingContext)
        {
            row.Children.Add(new MiniSpinner(10) { VerticalAlignment = VerticalAlignment.Center });
            row.Children.Add(ViewKit.Caption("正在压缩上下文…", 11, FontWeights.Medium, "TextSecondaryBrush"));
        }
        else
        {
            row.Children.Add(ViewKit.Icon("arrow.trianglehead.2.clockwise.rotate.90", 10, "TextSecondaryBrush"));
            row.Children.Add(ViewKit.Caption($"上下文约 {metrics.FormattedTokens}", 11, FontWeights.Normal,
                "TextSecondaryBrush", monospacedDigits: true));
            row.Children.Add(ViewKit.Caption("·", 11, FontWeights.Normal, "TextTertiaryBrush"));
            row.Children.Add(ViewKit.Caption("一键压缩", 11, FontWeights.Medium, "AppleBlueBrush"));
        }

        var pill = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCapsule"),
            Padding = new Thickness(11, 5, 11, 5),
            Child = row
        };
        var button = PlainButton.Make(pill, 999, () => Store.CompressCurrentRoomContext(),
            automationName: "压缩上下文",
            toolTip: "将历史对话总结写入 notes/BRIEF.md 并重置各成员长会话");
        button.IsEnabled = !Store.IsCompressingContext;
        button.HorizontalAlignment = HorizontalAlignment.Right;

        // HStack { Spacer(); Button } — the pill hugs the trailing edge.
        var host = new Grid();
        host.Children.Add(button);
        _contextHost.Content = host;
    }

    private void RefreshMentionPopup(List<AgentConfig> candidates)
    {
        if (candidates.Count == 0)
        {
            _mentionHost.Content = null;
            _mentionHost.Visibility = Visibility.Collapsed;
            return;
        }
        _mentionHost.Visibility = Visibility.Visible;

        var column = ViewKit.Column(2);
        var highlighted = Math.Min(_mentionSelectedIndex.Value, candidates.Count - 1);
        for (var index = 0; index < candidates.Count; index++)
        {
            var agent = candidates[index];
            var isHighlighted = index == highlighted;
            var row = ViewKit.Row(9);
            row.Children.Add(new ModelBrandAvatarView(agent, agent.Name, 20));
            row.Children.Add(ViewKit.Caption(agent.Name, 12.5, FontWeights.Medium, "TextPrimaryBrush"));
            row.Children.Add(ViewKit.Caption($"@{agent.Handle}", 11.5, FontWeights.Normal, "TextTertiaryBrush"));
            row.Children.Add(ViewKit.Spacer());
            row.Children.Add(ViewKit.Caption(agent.RoleSummary, 11, FontWeights.Normal, "TextTertiaryBrush",
                maxWidth: 220));

            var button = PlainButton.Make(row, 10, () => InsertMention(agent),
                automationName: agent.Name,
                padding: new Thickness(11, 7, 11, 7),
                stretch: true);
            if (isHighlighted) button.Background = ViewKit.Brush("SidebarRowSelectedFillBrush");
            button.MouseEnter += (_, _) =>
            {
                if (_mentionSelectedIndex.Value != index) _mentionSelectedIndex.Value = index;
            };
            column.Children.Add(button);
        }

        var card = new Border
        {
            Style = ViewKit.Resource<Style>("GlassCard"),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(6),
            MaxWidth = 460,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Child = column
        };
        ViewKit.Fade(card, visible: true, seconds: 0.18);
        _mentionHost.Content = card;
    }

    // MARK: - Actions

    private void SubmitInput()
    {
        var text = TrimmedInput;
        if (!Store.CanModifyData || text.Length == 0) return;
        _inputText.Value = "";
        _mentionDismissedAtText.Value = null;
        _mentionSelectedIndex.Value = 0;
        Store.SendUserMessage(text);
    }

    private void InsertMention(AgentConfig agent)
    {
        var text = _inputText.Value;
        var atIdx = text.LastIndexOf('@');
        _inputText.Value = atIdx >= 0 ? text[..atIdx] + $"@{agent.Handle} " : text + $"@{agent.Handle} ";
        _mentionSelectedIndex.Value = 0;
        _mentionDismissedAtText.Value = null;
        _field.CaretIndex = _field.Text.Length;
        _field.Focus();
    }

    private void PickFilesToAttach()
    {
        var panel = new Microsoft.Win32.OpenFileDialog
        {
            Title = "共享给群内 AI",
            Multiselect = true
        };
        if (panel.ShowDialog() == true)
        {
            Store.AttachFiles(panel.FileNames);
        }
    }

    // MARK: - Key handling (the Swift onKeyPress chain)

    private void OnFieldKey(object sender, KeyEventArgs args)
    {
        var candidates = MentionCandidates;
        switch (args.Key)
        {
            case Key.Up when candidates.Count > 0:
                _mentionSelectedIndex.Value =
                    (_mentionSelectedIndex.Value - 1 + candidates.Count) % candidates.Count;
                args.Handled = true;
                break;
            case Key.Down when candidates.Count > 0:
                _mentionSelectedIndex.Value = (_mentionSelectedIndex.Value + 1) % candidates.Count;
                args.Handled = true;
                break;
            case Key.Tab when candidates.Count > 0:
                InsertMention(candidates[Math.Clamp(_mentionSelectedIndex.Value, 0, candidates.Count - 1)]);
                args.Handled = true;
                break;
            case Key.Escape when candidates.Count > 0:
                _mentionDismissedAtText.Value = _inputText.Value;
                args.Handled = true;
                break;
            case Key.Enter when !args.KeyboardDevice.Modifiers.HasFlag(ModifierKeys.Shift):
                if (candidates.Count > 0)
                {
                    InsertMention(candidates[Math.Clamp(_mentionSelectedIndex.Value, 0, candidates.Count - 1)]);
                }
                else
                {
                    SubmitInput();
                }
                args.Handled = true;
                break;
        }
    }

    // MARK: - Permission popover

    private void OnShowPermissionPopoverChanged()
    {
        if (_showPermissionPopover.Value) OpenPermissionPopover();
        else ClosePermissionPopup();
    }

    private void OpenPermissionPopover()
    {
        if (_permissionPopup?.IsOpen == true) return;
        var content = Popovers.Surface(new PermissionModePopover(Store.PermissionMode, mode =>
        {
            Store.SelectPermissionMode(mode);
            _showPermissionPopover.Value = false;
        }), new Thickness(0));
        _permissionPopup = Popovers.Show(_permissionPill, content, PlacementMode.Top);
        _permissionPopup.Closed += (_, _) =>
        {
            if (_showPermissionPopover.Value) _showPermissionPopover.Value = false;
            _permissionPopup = null;
        };
    }

    private void ClosePermissionPopup()
    {
        if (_permissionPopup is { IsOpen: true } popup) popup.IsOpen = false;
        _permissionPopup = null;
    }

    private static Color WithAlpha(Color color, double opacity) => Color.FromArgb(
        (byte)Math.Round(color.A * opacity), color.R, color.G, color.B);
}
