using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;

namespace CrackCrew.App.Views;

/// <summary>
/// `Toggle("label", isOn:)` — the macOS switch: a pill with a sliding white knob. Green when on,
/// a quiet grey when off (the SwiftUI animation is omitted, per the port rules).
/// </summary>
public sealed class ToggleSwitch : Grid
{
    public static readonly DependencyProperty IsOnProperty = DependencyProperty.Register(
        nameof(IsOn), typeof(bool), typeof(ToggleSwitch),
        new FrameworkPropertyMetadata(false, FrameworkPropertyMetadataOptions.AffectsRender, OnIsOnChanged));

    private readonly Border _pill = new() { CornerRadius = new CornerRadius(12), BorderThickness = new Thickness(0.5) };
    private readonly Ellipse _knob = new() { Width = 20, Height = 20, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Left };

    public ToggleSwitch()
    {
        Width = 40;
        Height = 22;
        Cursor = Cursors.Hand;
        Children.Add(_pill);
        Children.Add(_knob);
        MouseLeftButtonUp += (_, _) => IsOn = !IsOn;
        ApplyState();
    }

    public bool IsOn
    {
        get => (bool)GetValue(IsOnProperty);
        set => SetValue(IsOnProperty, value);
    }

    /// `onChange(of:)` — raised after the user clicks (and after programmatic changes).
    public event Action<bool>? Toggled;

    private static void OnIsOnChanged(DependencyObject target, DependencyPropertyChangedEventArgs args)
    {
        var toggle = (ToggleSwitch)target;
        toggle.ApplyState();
        toggle.Toggled?.Invoke(toggle.IsOn);
    }

    private void ApplyState()
    {
        _pill.Background = ViewKit.Brush(IsOn ? "AppleGreenBrush" : "ControlSurfaceStrongBrush");
        _pill.BorderBrush = ViewKit.Brush("HairlineSubtleBrush");
        _knob.Fill = Brushes.White;
        _knob.Margin = new Thickness(IsOn ? 18 : 2, 1, 0, 1);
        _knob.Effect = new System.Windows.Media.Effects.DropShadowEffect
        {
            BlurRadius = 3,
            ShadowDepth = 1,
            Opacity = 0.25,
            Color = Colors.Black
        };
    }
}
