using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace CrackCrew.App.Views;

/// <summary>
/// `TextField("placeholder", text:)` / `TextEditor` / `SecureField` — a borderless text field with
/// grey placeholder text, meant to sit inside a grouped-form row or a chat-surface card. The field
/// carries no chrome of its own; the surrounding row paints the surface.
/// </summary>
public sealed class PlaceholderTextBox : Grid
{
    public static readonly DependencyProperty PlaceholderProperty = DependencyProperty.Register(
        nameof(Placeholder), typeof(string), typeof(PlaceholderTextBox),
        new FrameworkPropertyMetadata("", OnPlaceholderChanged));

    private readonly TextBox _editor = new()
    {
        BorderThickness = new Thickness(0),
        Background = Brushes.Transparent,
        Foreground = ViewKit.Brush("TextPrimaryBrush"),
        CaretBrush = ViewKit.Brush("TextPrimaryBrush"),
        VerticalAlignment = VerticalAlignment.Center
    };
    private readonly TextBlock _placeholder = new()
    {
        Foreground = ViewKit.Brush("TextTertiaryBrush"),
        VerticalAlignment = VerticalAlignment.Center,
        IsHitTestVisible = false
    };

    public PlaceholderTextBox(string placeholder, string text = "", bool multiline = false)
    {
        Placeholder = placeholder;
        _editor.Text = text;
        _editor.TextChanged += (_, _) => RefreshPlaceholder();
        _editor.VerticalContentAlignment = VerticalAlignment.Center;

        if (multiline)
        {
            _editor.AcceptsReturn = true;
            _editor.TextWrapping = TextWrapping.Wrap;
            _editor.VerticalScrollBarVisibility = ScrollBarVisibility.Auto;
            _editor.VerticalAlignment = VerticalAlignment.Top;
            _editor.VerticalContentAlignment = VerticalAlignment.Top;
            MinHeight = 54;
        }

        _placeholder.Text = placeholder;
        SetColumn(_placeholder, 0);
        Children.Add(_editor);
        Children.Add(_placeholder);
        RefreshPlaceholder();
    }

    public string Placeholder
    {
        get => (string)GetValue(PlaceholderProperty);
        set => SetValue(PlaceholderProperty, value);
    }

    /// The typed text — `text` binding read side.
    public string Text
    {
        get => _editor.Text;
        set
        {
            if (_editor.Text == value) return;
            _editor.Text = value;
            RefreshPlaceholder();
        }
    }

    /// The inner `TextBox` (`TextEditor(text:)` binding write side, events, selection…).
    public TextBox Editor => _editor;

    private static void OnPlaceholderChanged(DependencyObject target, DependencyPropertyChangedEventArgs args)
        => ((PlaceholderTextBox)target)._placeholder.Text = (string)args.NewValue;

    private void RefreshPlaceholder()
        => _placeholder.Visibility = _editor.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
}
