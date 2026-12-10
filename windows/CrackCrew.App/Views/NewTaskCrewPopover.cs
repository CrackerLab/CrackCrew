using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// NewTaskCrewPopover.swift — the crew picker behind the sidebar's 新任务 chevron: preset rows, the
/// custom checkbox list (with the folded free-pool section) and the create button.
/// </summary>
public sealed class NewTaskCrewPopover : StoreView
{
    private readonly Binding<HashSet<string>> _customNewTaskIds;
    private readonly Binding<bool> _showFreeNewTaskMembers;
    private readonly Action<IReadOnlyList<string>> _onCreate;
    private readonly SpacedPanel _stack = ViewKit.Column(8);

    public NewTaskCrewPopover(OrchestratorStore store, Binding<HashSet<string>> customNewTaskIds,
        Binding<bool> showFreeNewTaskMembers, Action<IReadOnlyList<string>> onCreate) : base(store)
    {
        _customNewTaskIds = customNewTaskIds;
        _showFreeNewTaskMembers = showFreeNewTaskMembers;
        _onCreate = onCreate;

        Width = 276;
        _customNewTaskIds.Changed += Update;
        _showFreeNewTaskMembers.Changed += Update;
        Unloaded += (_, _) =>
        {
            _customNewTaskIds.Changed -= Update;
            _showFreeNewTaskMembers.Changed -= Update;
        };
        Content = new Border { Padding = new Thickness(10), Child = _stack };
    }

    protected override void Update()
    {
        _stack.Children.Clear();
        var enabled = Store.Agents.Where(agent => agent.IsEnabled).ToList();
        var primaryEnabled = enabled.Where(agent => !agent.IsFreePoolAgent).ToList();
        var freeEnabled = enabled.Where(agent => agent.IsFreePoolAgent).ToList();
        var selected = _customNewTaskIds.Value;
        var selectedFreeCount = freeEnabled.Count(agent => selected.Contains(agent.Id));
        var hasNeon = primaryEnabled.Exists(agent => agent.Id == "neon");
        var hasGPT = primaryEnabled.Exists(agent => agent.Id == "gpt");
        var hasDeepSeek = primaryEnabled.Exists(agent => agent.Id == "deepseek");

        var title = ViewKit.Caption("按组合快速开群", 11.5, FontWeights.SemiBold, "TextSecondaryBrush");
        _stack.Children.Add(new Border { Padding = new Thickness(8, 4, 8, 0), Child = title });

        var presets = ViewKit.Column(3);
        presets.Children.Add(PresetRow("默认班底", "使用设置里的默认成员",
            Store.DefaultCrewIds.ToList()));
        if (primaryEnabled.Count > 1)
        {
            presets.Children.Add(PresetRow("主力全员", $"全部 {primaryEnabled.Count} 位主力成员",
                primaryEnabled.Select(agent => agent.Id).ToList()));
        }
        if (hasNeon && hasGPT)
        {
            presets.Children.Add(PresetRow("双核审稿", "Neon + GPT 6.2", ["neon", "gpt"]));
        }
        if (hasNeon && hasDeepSeek)
        {
            presets.Children.Add(PresetRow("轻量快跑", "Neon + DeepSeek", ["neon", "deepseek"]));
        }
        _stack.Children.Add(presets);

        _stack.Children.Add(new Separator { Margin = new Thickness(6, 0, 6, 0) });

        var customHeader = ViewKit.Row(0);
        customHeader.Children.Add(ViewKit.Caption("自定义勾选本群成员", 11.5, FontWeights.SemiBold, "TextSecondaryBrush"));
        customHeader.Children.Add(ShellKit.Spacer());
        if (selected.Count > 0)
        {
            var clear = ViewKit.Caption("清空", 10.5, FontWeights.Normal, "TextTertiaryBrush");
            clear.Cursor = System.Windows.Input.Cursors.Hand;
            clear.MouseLeftButtonUp += (_, _) => _customNewTaskIds.Value = [];
            customHeader.Children.Add(clear);
        }
        _stack.Children.Add(new Border { Padding = new Thickness(8, 0, 8, 0), Child = customHeader });

        var list = new StackPanel();
        foreach (var agent in primaryEnabled)
        {
            list.Children.Add(CheckboxRow(agent));
        }

        if (freeEnabled.Count > 0)
        {
            var expanded = _showFreeNewTaskMembers.Value;
            list.Children.Add(FreeSectionHeader(freeEnabled.Count, selectedFreeCount, expanded));

            if (expanded)
            {
                var freeList = ViewKit.Column(2);
                foreach (var agent in freeEnabled)
                {
                    freeList.Children.Add(CheckboxRow(agent));
                }
                list.Children.Add(freeList);
            }
        }

        _stack.Children.Add(new ScrollViewer
        {
            Content = list,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            MaxHeight = 230
        });

        var createLabel = selected.Count == 0 ? "请勾选要拉入的成员" : $"按所选成员创建（{selected.Count} 位）";
        var create = ViewKit.Caption(createLabel, 12, FontWeights.SemiBold, "TextPrimaryBrush");
        create.Foreground = Brushes.White;
        create.TextAlignment = TextAlignment.Center;
        var createButton = new Border
        {
            Background = ViewKit.Brush("UserBubbleBlueBrush"),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(0, 7, 0, 7),
            Cursor = System.Windows.Input.Cursors.Hand,
            Child = create,
            Opacity = selected.Count == 0 ? 0.45 : 1.0,
            Margin = new Thickness(0, 2, 0, 0)
        };
        createButton.MouseLeftButtonUp += (_, _) =>
        {
            if (_customNewTaskIds.Value.Count == 0) return;
            var ordered = enabled.Select(agent => agent.Id).Where(selected.Contains).ToList();
            _onCreate(ordered);
        };
        _stack.Children.Add(createButton);
    }

    // MARK: - Rows

    private FrameworkElement CheckboxRow(AgentConfig agent)
    {
        var checked_ = _customNewTaskIds.Value.Contains(agent.Id);
        var mark = ViewKit.Icon(checked_ ? "checkmark.circle.fill" : "circle", 13,
            checked_ ? "AppleBlueBrush" : "TextTertiaryBrush");
        var row = ViewKit.Row(8);
        row.Children.Add(mark);
        row.Children.Add(ViewKit.Caption(agent.Name, 12.5, FontWeights.Medium, "TextPrimaryBrush"));
        row.Children.Add(ViewKit.Caption($"@{agent.Handle}", 10.5, FontWeights.Normal, "TextTertiaryBrush"));
        row.Children.Add(ShellKit.Spacer());
        var button = new Border
        {
            Background = Brushes.Transparent,
            Padding = new Thickness(8, 5, 8, 5),
            Cursor = System.Windows.Input.Cursors.Hand,
            Child = row
        };
        button.MouseLeftButtonUp += (_, _) =>
        {
            var next = new HashSet<string>(_customNewTaskIds.Value, StringComparer.Ordinal);
            if (checked_) next.Remove(agent.Id);
            else next.Add(agent.Id);
            _customNewTaskIds.Value = next;
        };
        return button;
    }

    private FrameworkElement PresetRow(string title, string subtitle, IReadOnlyList<string> ids)
    {
        var column = ViewKit.Column(1);
        column.Children.Add(ViewKit.Caption(title, 12.5, FontWeights.Medium, "TextPrimaryBrush"));
        column.Children.Add(ViewKit.Caption(subtitle, 10.5, FontWeights.Normal, "TextSecondaryBrush"));

        var row = ViewKit.Row(0);
        var textHost = new Border { Child = column, HorizontalAlignment = HorizontalAlignment.Stretch };
        var arrow = ViewKit.Icon("arrow.right", 10, "TextTertiaryBrush");
        arrow.FontWeight = FontWeights.SemiBold;
        arrow.VerticalAlignment = VerticalAlignment.Center;

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(textHost, 0);
        grid.Children.Add(textHost);
        Grid.SetColumn(arrow, 1);
        grid.Children.Add(arrow);

        var button = new Border
        {
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(8, 6, 8, 6),
            Cursor = System.Windows.Input.Cursors.Hand,
            Child = grid
        };
        button.MouseLeftButtonUp += (_, _) => _onCreate(ids);
        return button;
    }

    private FrameworkElement FreeSectionHeader(int freeCount, int selectedFreeCount, bool expanded)
    {
        var row = ViewKit.Row(6);
        var chevron = ViewKit.Icon("chevron.right", 9, "TextTertiaryBrush");
        chevron.FontWeight = FontWeights.SemiBold;
        chevron.Width = 10;
        chevron.LayoutTransform = new RotateTransform(expanded ? 90 : 0);
        row.Children.Add(chevron);
        row.Children.Add(ViewKit.Caption($"免费模型成员（{freeCount}）", 11, FontWeights.Medium, "TextSecondaryBrush"));
        row.Children.Add(ShellKit.Spacer());
        if (selectedFreeCount > 0)
        {
            row.Children.Add(ViewKit.Caption($"已选 {selectedFreeCount}", 10, FontWeights.Medium, "AppleBlueBrush"));
        }
        else
        {
            row.Children.Add(ViewKit.Caption(expanded ? "收起" : "展开", 10, FontWeights.Normal, "TextTertiaryBrush"));
        }

        var header = new Border
        {
            Background = new SolidColorBrush(WithAlpha(ViewKit.Color("SubtlePillFillBrush"), 0.65)),
            CornerRadius = new CornerRadius(7),
            Padding = new Thickness(8, 6, 8, 6),
            Cursor = System.Windows.Input.Cursors.Hand,
            Child = row
        };
        header.MouseLeftButtonUp += (_, _) =>
        {
            var willExpand = !_showFreeNewTaskMembers.Value;
            _showFreeNewTaskMembers.Value = willExpand;
            if (willExpand)
            {
                _ = Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.Background,
                    () => header.BringIntoView());
            }
        };
        return header;
    }

    private static Color WithAlpha(Color color, double opacity) =>
        Color.FromArgb((byte)Math.Round(opacity * 255), color.R, color.G, color.B);
}
