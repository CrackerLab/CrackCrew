using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace CrackCrew.App.Views;

/// <summary>
/// `TextField("placeholder", text:)` / `TextEditor` / `SecureField` — a borderless text field with
/// grey placeholder text, meant to sit inside a grouped-form row or a chat-surface card. The field
/// carries no chrome of its own; the surrounding row paints the surface. A `secure` field masks its
/// text like `SecureField` does (API keys).
/// </summary>
public sealed class PlaceholderTextBox : Grid
{
    public static readonly DependencyProperty PlaceholderProperty = DependencyProperty.Register(
        nameof(Placeholder), typeof(string), typeof(PlaceholderTextBox),
        new FrameworkPropertyMetadata("", OnPlaceholderChanged));

    private readonly Control _input;
    private readonly TextBlock _placeholder = new()
    {
        Foreground = ViewKit.Brush("TextTertiaryBrush"),
        VerticalAlignment = VerticalAlignment.Center,
        IsHitTestVisible = false
    };

    public PlaceholderTextBox(string placeholder, string text = "", bool multiline = false, bool secure = false)
    {
        Placeholder = placeholder;
        if (secure)
        {
            var password = new PasswordBox
            {
                BorderThickness = new Thickness(0),
                Background = Brushes.Transparent,
                Foreground = ViewKit.Brush("TextPrimaryBrush"),
                CaretBrush = ViewKit.Brush("TextPrimaryBrush"),
                VerticalContentAlignment = VerticalAlignment.Center,
                Padding = new Thickness(0)
            };
            password.Password = text;
            password.PasswordChanged += (_, _) => RefreshPlaceholder();
            _input = password;
        }
        else
        {
            var editor = NewEditor();
            editor.Text = text;
            editor.TextChanged += (_, _) => RefreshPlaceholder();
            editor.VerticalContentAlignment = VerticalAlignment.Center;
            _input = editor;
            if (multiline)
            {
                editor.AcceptsReturn = true;
                editor.TextWrapping = TextWrapping.Wrap;
                editor.VerticalScrollBarVisibility = ScrollBarVisibility.Auto;
                editor.VerticalAlignment = VerticalAlignment.Top;
                editor.VerticalContentAlignment = VerticalAlignment.Top;
                MinHeight = 54;
            }
        }

        _placeholder.Text = placeholder;
        SetColumn(_placeholder, 0);
        Children.Add(_input);
        Children.Add(_placeholder);
        RefreshPlaceholder();
    }

    private static TextBox NewEditor() => new()
    {
        BorderThickness = new Thickness(0),
        Background = Brushes.Transparent,
        Foreground = ViewKit.Brush("TextPrimaryBrush"),
        CaretBrush = ViewKit.Brush("TextPrimaryBrush"),
        VerticalAlignment = VerticalAlignment.Center
    };

    /// Raised on every edit of either kind of field (`onChange(of: text)`).
    public event Action? TextChanged;

    public string Placeholder
    {
        get => (string)GetValue(PlaceholderProperty);
        set => SetValue(PlaceholderProperty, value);
    }

    /// The typed text — `text` binding read side. A secure field reports the masked text itself.
    public string Text
    {
        get => _input is PasswordBox password ? password.Password : ((TextBox)_input).Text;
        set
        {
            if (Text == value) return;
            if (_input is PasswordBox secure) secure.Password = value;
            else ((TextBox)_input).Text = value;
            RefreshPlaceholder();
        }
    }

    /// The inner `TextBox` (`TextEditor(text:)` binding write side, events, selection…). Null for a
    /// secure field — use <see cref="Text"/> and <see cref="TextChanged"/> there.
    public TextBox? Editor => _input as TextBox;

    private static void OnPlaceholderChanged(DependencyObject target, DependencyPropertyChangedEventArgs args)
        => ((PlaceholderTextBox)target)._placeholder.Text = (string)args.NewValue;

    private void RefreshPlaceholder()
    {
        _placeholder.Visibility = Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        TextChanged?.Invoke();
    }
}
