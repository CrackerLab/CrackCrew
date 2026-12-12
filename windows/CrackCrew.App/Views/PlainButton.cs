using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace CrackCrew.App;

/// <summary>
/// `Button { … }.buttonStyle(.plain)` — chrome-less in both themes: a transparent hit target with the
/// content inside a rounded border that only paints when the caller sets a background (the conditional
/// highlight fills of the SwiftUI rows).
/// </summary>
public static class PlainButton
{
    public static Button Make(UIElement content, double cornerRadius, Action? onClick = null,
        string? automationName = null, string? toolTip = null, Thickness? padding = null, bool stretch = false)
    {
        var root = new FrameworkElementFactory(typeof(Border));
        root.Name = "Root";
        root.SetValue(Border.BackgroundProperty, new TemplateBindingExtension(Control.BackgroundProperty));
        root.SetValue(Border.PaddingProperty, new TemplateBindingExtension(Control.PaddingProperty));
        root.SetValue(Border.CornerRadiusProperty, new CornerRadius(cornerRadius));
        root.SetValue(Border.BorderThicknessProperty, new Thickness(0));
        root.SetValue(Border.SnapsToDevicePixelsProperty, true);

        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetValue(FrameworkElement.HorizontalAlignmentProperty,
            stretch ? HorizontalAlignment.Stretch : HorizontalAlignment.Center);
        presenter.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        root.AppendChild(presenter);

        var button = new Button
        {
            Template = new ControlTemplate(typeof(Button)) { VisualTree = root },
            Background = Brushes.Transparent,
            Content = content,
            Cursor = Cursors.Hand,
            Focusable = false
        };
        if (padding is { } value) button.Padding = value;
        if (onClick is not null) button.Click += (_, _) => onClick();
        if (automationName is not null) System.Windows.Automation.AutomationProperties.SetName(button, automationName);
        if (toolTip is not null) button.ToolTip = toolTip;
        return button;
    }
}
