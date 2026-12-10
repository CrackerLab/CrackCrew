using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace CrackCrew.App.Views;

/// <summary>
/// `Picker(…).pickerStyle(.segmented)` — a pill of toggle segments; the selected one is raised
/// against the quiet container fill.
/// </summary>
public sealed class SegmentedPicker : Grid
{
    private string[] _labels;
    private int _selectedIndex;
    private readonly Border _container;

    public SegmentedPicker(params string[] labels)
    {
        _labels = labels;
        _container = new Border
        {
            Background = ViewKit.Brush("SubtlePillFillBrush"),
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(2),
            Child = this
        };
        SetColumns();
    }

    public int SelectedIndex
    {
        get => _selectedIndex;
        set
        {
            if (_selectedIndex == value) return;
            _selectedIndex = value;
            RefreshSelection();
        }
    }

    public event Action<int>? SelectedIndexChanged;

    /// The raised pill, for layout (`Picker().frame(width:)` sizes the control, not the pill).
    public FrameworkElement Container => _container;

    /// Replaces the segment labels (the memory sheet's count suffix changes as skills load).
    public void SetLabels(params string[] labels)
    {
        _labels = labels;
        SetColumns();
    }

    private void SetColumns()
    {
        Children.Clear();
        ColumnDefinitions.Clear();
        for (var index = 0; index < _labels.Length; index++)
        {
            ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var captured = index;
            var cell = new Border
            {
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(6, 3, 6, 3),
                Cursor = Cursors.Hand,
                Child = new TextBlock
                {
                    Text = _labels[index],
                    FontSize = 12,
                    Foreground = ViewKit.Brush(index == _selectedIndex ? "TextPrimaryBrush" : "TextSecondaryBrush"),
                    FontWeight = index == _selectedIndex ? FontWeights.Medium : FontWeights.Normal,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    TextAlignment = TextAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                }
            };
            cell.MouseLeftButtonUp += (_, _) =>
            {
                if (SelectedIndex == captured) return;
                SelectedIndex = captured;
                SelectedIndexChanged?.Invoke(captured);
            };
            cell.MouseEnter += (_, _) =>
            {
                if (index != _selectedIndex) cell.Background = ViewKit.Brush("SidebarRowHoverFillBrush");
            };
            cell.MouseLeave += (_, _) => RefreshSelection();
            SetColumn(cell, index);
            Children.Add(cell);
        }
    }

    private void RefreshSelection()
    {
        for (var index = 0; index < Children.Count; index++)
        {
            if (Children[index] is not Border cell) continue;
            var selected = index == _selectedIndex;
            cell.Background = selected ? ViewKit.Brush("ControlSurfaceStrongBrush") : null;
            if (cell.Child is TextBlock label)
            {
                label.Foreground = ViewKit.Brush(selected ? "TextPrimaryBrush" : "TextSecondaryBrush");
                label.FontWeight = selected ? FontWeights.Medium : FontWeights.Normal;
            }
        }
    }
}
