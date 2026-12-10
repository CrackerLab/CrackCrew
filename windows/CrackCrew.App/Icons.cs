using System.Globalization;
using System.Windows.Controls;
using System.Windows;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App;

/// <summary>
/// SF Symbol names used by the macOS views, mapped to Segoe Fluent Icons glyphs (Segoe MDL2 Assets
/// on Windows 10; the two fonts share code points). Every glyph was rendered and checked against
/// its symbol rather than taken from memory. Views keep referring to the original symbol names, e.g.
/// <c>Icons.Glyph("arrow.clockwise")</c>, so the mapping stays in one place.
/// </summary>
public static class Icons
{
    private static readonly Dictionary<string, string> Map = new(StringComparer.Ordinal)
    {
        ["chevron.up.chevron.down"] = "\uE8CB",
        ["chevron.right"] = "\uE76C",
        ["chevron.left"] = "\uE76B",
        ["chevron.down"] = "\uE70D",
        ["chevron.up"] = "\uE70E",
        ["xmark"] = "\uE711",
        ["xmark.circle.fill"] = "\uE894",
        ["sparkles"] = "\uE735",
        ["brain"] = "\uE9D9",
        ["paperclip"] = "\uE723",
        ["checkmark"] = "\uE73E",
        ["checkmark.circle.fill"] = "\uE73E",
        ["doc.text.magnifyingglass"] = "\uE721",
        ["chart.bar.xaxis"] = "\uE9D2",
        ["arrow.clockwise"] = "\uE72C",
        ["tray"] = "\uE7B8",
        ["trash"] = "\uE74D",
        ["stop.fill"] = "\uE71A",
        ["square.grid.2x2"] = "\uE80A",
        ["slider.horizontal.3"] = "\uE9E9",
        ["sidebar.left"] = "\uE700",
        ["qrcode"] = "\uEEA3",
        ["plus.circle.fill"] = "\uECC8",
        ["plus.circle"] = "\uECC8",
        ["plus"] = "\uE710",
        ["minus"] = "\uE738",
        ["play.fill"] = "\uE768",
        ["person.badge.plus"] = "\uE77B",
        ["magnifyingglass"] = "\uE721",
        ["line.3.horizontal.decrease.circle"] = "\uE71C",
        ["info.circle"] = "\uE946",
        ["gearshape"] = "\uE713",
        ["folder"] = "\uE8B7",
        ["ellipsis"] = "\uE712",
        ["doc.text"] = "\uE8A5",
        ["doc.badge.plus"] = "\uE8A5",
        ["clock.arrow.circlepath"] = "\uE81C",
        ["circle"] = "\uE915",
        ["arrow.uturn.backward.circle.fill"] = "\uE7A7",
        ["arrow.uturn.backward"] = "\uE7A7",
        ["arrow.up.right.square"] = "\uE8A7",
        ["arrow.up.right"] = "\uE8A7",
        ["arrow.up.forward"] = "\uE8A7",
        ["arrow.up"] = "\uE74A",
        ["arrow.turn.down.right"] = "\uE72A",
        ["arrow.trianglehead.2.clockwise.rotate.90"] = "\uE9F9",
        ["arrow.right"] = "\uE72A",
        ["lock.shield"] = "\uE72E",
        ["checkmark.shield"] = "\uE73E",
        ["bolt.shield"] = "\uE945",
        // Added with the views; each is the nearest Segoe Fluent glyph, picked from a rendered sheet.
        ["person.2"] = "\uE716",
        ["person.2.fill"] = "\uE716",
        ["sparkles.rectangle.stack"] = "\uE81E",
        ["internaldrive"] = "\uE912",
        ["ladybug"] = "\uE90F",
        ["doc.on.doc"] = "\uE8C8",
        ["doc.on.doc.fill"] = "\uE8C8",
        ["doc.richtext"] = "\uE8A5",
        ["doc"] = "\uE8A5",
        ["photo"] = "\uE91B",
        ["tablecells"] = "\uE80A",
        ["chevron.left.forwardslash.chevron.right"] = "\uE943",
        ["arrow.down"] = "\uE896",
        ["checklist"] = "\uE9D5",
        ["message.fill"] = "\uE90A",
        ["exclamationmark.triangle"] = "\uE7BA",
        ["link"] = "\uE71B",
        ["chart.bar.fill"] = "\uE9D9",
        ["bolt.circle.fill"] = "\uE945",
        ["dollarsign.circle.fill"] = "\uE81D",
        ["arrow.triangle.2.circlepath"] = "\uE895"
    };

    /// The glyph for an SF Symbol name; falls back to a bullet when the name is unmapped.
    public static string Glyph(string symbolName) => Map.GetValueOrDefault(symbolName, "\uE710");

    public static bool IsMapped(string symbolName) => Map.ContainsKey(symbolName);

    public static IEnumerable<string> SymbolNames => Map.Keys.OrderBy(name => name, StringComparer.Ordinal);

    /// A <see cref="TextBlock"/> showing the glyph in the icon font at the given size.
    public static TextBlock Element(string symbolName, double size = 14, Brush? foreground = null)
    {
        return new TextBlock
        {
            Text = Glyph(symbolName),
            FontFamily = (FontFamily)Application.Current.FindResource("IconFontFamily"),
            FontSize = size,
            Foreground = foreground ?? (Brush)Application.Current.FindResource("TextSecondaryBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };
    }

    /// The brush registered for an agent accent (`AccentCyanBrush` … `AccentPurpleBrush`).
    public static Brush AccentBrush(CrackCrew.Core.AgentAccent accent)
    {
        var key = "Accent" + accent + "Brush";
        return Application.Current.TryFindResource(key) as Brush ?? Brushes.Gray;
    }

    /// <summary>Pack URI of a model brand icon shipped next to the macOS app.</summary>
    public static Uri BrandIcon(string fileName) =>
        new("pack://application:,,,/Assets/ModelIcons/" + fileName, UriKind.Absolute);

    public static readonly string[] BrandIconNames =
        ["claude.png", "deepseek.png", "gemini.png", "kimi.png", "minimax.png", "openai.png", "qwen.png"];

    /// sRGB components of the accent for places that need a <see cref="Color"/>.
    public static Color AccentColor(CrackCrew.Core.AgentAccent accent)
    {
        var (red, green, blue) = accent.Color();
        return Color.FromRgb((byte)Math.Round(red * 255), (byte)Math.Round(green * 255), (byte)Math.Round(blue * 255));
    }

    /// "#RRGGBB" form, used where an accent is embedded in text.
    public static string AccentHex(CrackCrew.Core.AgentAccent accent) =>
        AccentColor(accent).ToString(CultureInfo.InvariantCulture)[..7];
}
