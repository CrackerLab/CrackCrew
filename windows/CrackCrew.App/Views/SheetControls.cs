using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Input = System.Windows.Input;

namespace CrackCrew.App.Views;

/// <summary>
/// Builders for the grouped forms of the sheets (`Form { Section("…") { … } }.formStyle(.grouped)`):
/// a small header, a rounded card, rows separated by inset hairlines. Also the row builders the
/// Swift forms use — plain text fields, toggles and steppers.
/// </summary>
public static class SheetControls
{
    /// <summary>`Section("标题") { rows }` — header text + a card of hairline-separated rows.</summary>
    public static FrameworkElement Section(string title, params FrameworkElement[] rows)
    {
        var column = ViewKit.Column(0);
        var first = true;
        foreach (var row in rows)
        {
            if (!first)
            {
                column.Children.Add(new System.Windows.Shapes.Rectangle
                {
                    Height = 0.5,
                    Fill = ViewKit.Brush("HairlineSubtleBrush"),
                    HorizontalAlignment = HorizontalAlignment.Stretch
                });
            }
            first = false;
            column.Children.Add(row);
        }
        return ViewKit.Column(6).With(
            new TextBlock
            {
                Text = title,
                FontSize = 12.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = ViewKit.Brush("TextSecondaryBrush"),
                Margin = new Thickness(14, 0, 0, 0)
            },
            new Border
            {
                Background = ViewKit.Brush("IncomingBubbleFillBrush"),
                BorderBrush = ViewKit.Brush("HairlineSubtleBrush"),
                BorderThickness = new Thickness(0.55),
                CornerRadius = new CornerRadius(10),
                Child = column
            });
    }

    /// <summary>A `Form` row: content on the card surface with the standard inset.</summary>
    public static Border FormRow(FrameworkElement content, double verticalPadding = 9)
        => new Border
        {
            Padding = new Thickness(14, verticalPadding, 14, verticalPadding),
            Child = content
        };

    /// <summary>A headerless section — just the card of hairline-separated rows (a bare `Form`).</summary>
    public static FrameworkElement CardRows(params FrameworkElement[] rows)
    {
        var column = ViewKit.Column(0);
        var first = true;
        foreach (var row in rows)
        {
            if (!first)
            {
                column.Children.Add(new System.Windows.Shapes.Rectangle
                {
                    Height = 0.5,
                    Fill = ViewKit.Brush("HairlineSubtleBrush"),
                    HorizontalAlignment = HorizontalAlignment.Stretch
                });
            }
            first = false;
            column.Children.Add(row);
        }
        return new Border
        {
            Background = ViewKit.Brush("IncomingBubbleFillBrush"),
            BorderBrush = ViewKit.Brush("HairlineSubtleBrush"),
            BorderThickness = new Thickness(0.55),
            CornerRadius = new CornerRadius(10),
            Child = column
        };
    }

    /// <summary>`TextField("占位", text: $x)` — a full-width field row.</summary>
    public static FrameworkElement TextFieldRow(string placeholder, string text, Action<string> onChanged,
        bool multiline = false, double? minHeight = null)
    {
        var field = new PlaceholderTextBox(placeholder, text, multiline);
        // plain fields always have an Editor (only `secure: true` swaps in a PasswordBox)
        field.Editor!.TextChanged += (_, _) => onChanged(field.Editor!.Text);
        if (minHeight is { } height) field.MinHeight = height;
        return FormRow(field, multiline ? 8 : 9);
    }

    /// <summary>`Toggle("标签", isOn: $x)` — label left, switch right.</summary>
    public static FrameworkElement ToggleRow(string label, bool isOn, Action<bool> onChanged)
    {
        var row = ViewKit.Row(10);
        row.Children.Add(new TextBlock
        {
            Text = label,
            FontSize = 13,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        });
        row.Children.Add(ViewKit.Spacer());
        var toggle = new ToggleSwitch { IsOn = isOn, VerticalAlignment = VerticalAlignment.Center };
        toggle.Toggled += value => onChanged(value);
        row.Children.Add(toggle);
        return FormRow(row, 7);
    }

    /// <summary>`Stepper("标签：N …", value: $x, in: min...max)` — label left, − / + at the right.</summary>
    public static FrameworkElement StepperRow(string label, int value, int min, int max, Action<int> onChanged)
    {
        var caption = new TextBlock
        {
            Text = label,
            FontSize = 13,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        };
        var row = ViewKit.Row(8);
        row.Children.Add(caption);
        row.Children.Add(ViewKit.Spacer());

        // The row rebuilds with the new value (the caller re-runs Update), so the local `value`
        // reflects the fresh construction each time.
        var minus = StepButton("minus", () => { onChanged(value - 1); });
        var plus = StepButton("plus", () => { onChanged(value + 1); });

        void Refresh()
        {
            minus.Opacity = value <= min ? 0.35 : 1.0;
            plus.Opacity = value >= max ? 0.35 : 1.0;
            minus.IsEnabled = value > min;
            plus.IsEnabled = value < max;
        }

        row.Children.Add(minus);
        row.Children.Add(plus);
        Refresh();
        return FormRow(row, 5);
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

    /// <summary>`LabeledContent("标签") { value }` — label left, value right-aligned.</summary>
    public static FrameworkElement LabelWithValue(string label, FrameworkElement value)
    {
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var caption = new TextBlock
        {
            Text = label,
            FontSize = 13,
            Foreground = ViewKit.Brush("TextPrimaryBrush"),
            VerticalAlignment = VerticalAlignment.Center
        };
        Grid.SetColumn(caption, 0);
        Grid.SetColumn(value, 1);
        value.HorizontalAlignment = HorizontalAlignment.Right;
        value.VerticalAlignment = VerticalAlignment.Center;
        grid.Children.Add(caption);
        grid.Children.Add(value);
        return grid;
    }

    /// <summary>Monospaced value text (`font(.system(size: 12, design: .monospaced))`).</summary>
    public static TextBlock MonoText(string text, double size, string brushKey)
        => new()
        {
            Text = text,
            FontSize = size,
            FontFamily = new FontFamily("Consolas"),
            Foreground = ViewKit.Brush(brushKey),
            VerticalAlignment = VerticalAlignment.Center
        };

    /// <summary>`Text(...)` with an explicit line spacing (`lineSpacing:`).</summary>
    public static TextBlock BodySpaced(string text, double size, string brushKey, double lineSpacing)
        => new()
        {
            Text = text,
            FontSize = size,
            Foreground = ViewKit.Brush(brushKey),
            TextWrapping = TextWrapping.Wrap,
            LineHeight = size * 1.21 + lineSpacing,
            LineStackingStrategy = LineStackingStrategy.BlockLineHeight
        };

    /// <summary>`adaptiveChatSurface(cornerRadius:)` — the crisp card surface used inside sheets.</summary>
    public static Border ChatCard(FrameworkElement content, double cornerRadius, Thickness? padding = null)
    {
        Detach(content);
        return new Border
        {
            Background = ViewKit.Brush("IncomingBubbleFillBrush"),
            BorderBrush = ViewKit.Brush("HairlineSubtleBrush"),
            BorderThickness = new Thickness(0.55),
            CornerRadius = new CornerRadius(cornerRadius),
            Padding = padding ?? new Thickness(0),
            Child = content
        };
    }

    /// <summary>
    /// Detaches an element from its current parent, so a cached control (the memory editor) can be
    /// re-hosted in a rebuilt card — WPF forbids a second logical parent.
    /// </summary>
    public static void Detach(FrameworkElement element)
    {
        switch (element.Parent)
        {
            case Border border: border.Child = null; break;
            case Panel panel: panel.Children.Remove(element); break;
            case ContentControl contentControl: contentControl.Content = null; break;
            case Decorator decorator: decorator.Child = null; break;
        }
    }

    /// <summary>A small round `xmark` close button, as the sheet headers use (`取消` / round chrome).</summary>
    public static Button RoundCloseButton(Action onClick)
    {
        var button = new Button
        {
            Style = ViewKit.Resource<Style>("GhostIconButton"),
            Content = Icons.Element("xmark", 11, ViewKit.Brush("TextSecondaryBrush")),
            Width = 24,
            Height = 24,
            FontWeight = FontWeights.SemiBold,
            Cursor = Input.Cursors.Hand
        };
        button.Background = ViewKit.Brush("SubtlePillFillBrush");
        button.Click += (_, _) => onClick();
        System.Windows.Automation.AutomationProperties.SetName(button, "关闭");
        return button;
    }
}

/// <summary>`VStack { a; b; … }` write side — appends children fluently.</summary>
public static class SpacedPanelExtensions
{
    public static SpacedPanel With(this SpacedPanel panel, params UIElement[] children)
    {
        foreach (var child in children) panel.Children.Add(child);
        return panel;
    }
}
