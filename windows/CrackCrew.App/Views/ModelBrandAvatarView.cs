using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using CrackCrew.Core;

namespace CrackCrew.App.Views;

/// <summary>
/// ModelAvatarView.swift — the official bundled brand icon of an agent's model, falling back to a
/// crisp initial letter on an Apple gradient for custom/unknown models, with the busy ring drawn on
/// top. The macOS build loads `ModelIcons/&lt;brand&gt;.png` from its bundle; the Windows build loads
/// the same PNGs through the pack URI <see cref="Icons.BrandIcon"/>.
/// </summary>
public sealed class ModelBrandAvatarView : FrameworkElement
{
    private static readonly Dictionary<ModelBrand, ImageSource> BrandImageCache = [];

    private readonly double _size;
    private readonly AgentConfig? _agent;
    private readonly string _fallbackName;

    private readonly UIElement _visual;

    public ModelBrandAvatarView(AgentConfig? agent, string fallbackName, double size = 32)
    {
        _agent = agent;
        _fallbackName = fallbackName;
        _size = size;
        _visual = BuildVisual();
        AddLogicalChild(_visual);
        AddVisualChild(_visual);
    }

    /// `var isBusy: Bool = false` — the streaming ring; the constructor contract fixes the rest.
    public bool IsBusy { get; set; }

    public ModelBrand Brand => ModelBrandExtensions.Detect(_agent);

    private ImageSource? OfficialImage
    {
        get
        {
            var brand = Brand;
            if (brand == ModelBrand.Generic) return null;
            if (BrandImageCache.TryGetValue(brand, out var hit)) return hit;
            try
            {
                var image = new System.Windows.Media.Imaging.BitmapImage(Icons.BrandIcon(brand.FileName()));
                BrandImageCache[brand] = image;
                return image;
            }
            catch
            {
                // The macOS loader returns nil when the resource is missing and falls back to the letter.
                return null;
            }
        }
    }

    private UIElement BuildVisual()
    {
        var size = _size;
        var dark = ViewKit.IsDark;

        var stack = new Grid { Width = size, Height = size };

        var image = OfficialImage;
        if (image is not null)
        {
            // Crisp pure-white circular badge so every official brand logo renders in authentic colors.
            stack.Children.Add(new System.Windows.Shapes.Ellipse
            {
                Width = size,
                Height = size,
                Fill = Brushes.White
            });
            var inner = size * 0.68;
            stack.Children.Add(new Image
            {
                Source = image,
                Width = inner,
                Height = inner,
                Stretch = Stretch.Uniform,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            });
            stack.Children.Add(new System.Windows.Shapes.Ellipse
            {
                Width = size,
                Height = size,
                Stroke = new SolidColorBrush(dark ? Color.FromArgb(0x38, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x17, 0x00, 0x00, 0x00)),
                StrokeThickness = 0.55
            });
        }
        else
        {
            // Clean Apple gradient + SF Rounded initial letter fallback for custom/unknown AI models.
            var accent = _agent is { } config ? Icons.AccentColor(config.Accent) : ViewKit.Color("AppleBlueBrush");
            stack.Children.Add(new System.Windows.Shapes.Ellipse
            {
                Width = size,
                Height = size,
                Fill = new LinearGradientBrush
                {
                    StartPoint = new Point(0.5, 0),
                    EndPoint = new Point(0.5, 1),
                    GradientStops =
                    [
                        new GradientStop(WithAlpha(accent, 0.95), 0),
                        new GradientStop(WithAlpha(accent, 0.70), 1)
                    ]
                }
            });
            var letter = Text.Prefix(_agent?.Name ?? _fallbackName, 1).ToUpperInvariant();
            stack.Children.Add(new TextBlock
            {
                Text = letter,
                FontSize = size * 0.44,
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            });
            stack.Children.Add(new System.Windows.Shapes.Ellipse
            {
                Width = size,
                Height = size,
                Stroke = new SolidColorBrush(Color.FromArgb(0x3D, 0xFF, 0xFF, 0xFF)),
                StrokeThickness = 0.5
            });
        }

        if (IsBusy)
        {
            // `.overlay(Circle().strokeBorder(isBusy ? appleBlue.opacity(0.90) : clear, lineWidth: 1.2))`
            var ring = new System.Windows.Shapes.Ellipse
            {
                Width = size,
                Height = size,
                Stroke = new SolidColorBrush(WithAlpha(ViewKit.Color("AppleBlueBrush"), 0.90)),
                StrokeThickness = 1.2
            };
            stack.Children.Add(ring);
        }

        return stack;
    }

    private static Color WithAlpha(Color color, double opacity) => Color.FromArgb(
        (byte)Math.Round(color.A * opacity), color.R, color.G, color.B);

    protected override int VisualChildrenCount => 1;

    protected override Visual GetVisualChild(int index) => _visual;

    protected override Size MeasureOverride(Size availableSize) => new(_size, _size);

    protected override Size ArrangeOverride(Size finalSize)
    {
        _visual.Arrange(new Rect(0, 0, _size, _size));
        return new Size(_size, _size);
    }
}

/// `enum ModelBrand: String` — raw values double as the bundled PNG file names.
public enum ModelBrand
{
    Gemini,
    Openai,
    Deepseek,
    Claude,
    Minimax,
    Qwen,
    Kimi,
    Generic
}

public static class ModelBrandExtensions
{
    /// The bundled PNG file name (`Bundle.main.url(forResource: brand.rawValue, withExtension: "png")`).
    public static string FileName(this ModelBrand brand) => brand.ToString().ToLowerInvariant() + ".png";

    /// `ModelBrand.detect(for:)` — keyword scan over the agent identity, driver as the tie-breaker.
    public static ModelBrand Detect(AgentConfig? agent)
    {
        if (agent is null) return ModelBrand.Generic;
        var combined = $"{agent.Id} {agent.Handle} {agent.Name} {agent.ModelId}".ToLowerInvariant();
        if (combined.Contains("claude") || combined.Contains("anthropic") || combined.Contains("opus") || combined.Contains("sonnet"))
        {
            return ModelBrand.Claude;
        }
        if (combined.Contains("gemini") || combined.Contains("neon") || combined.Contains("antigravity") || agent.Driver == DriverType.AgyCLI)
        {
            return ModelBrand.Gemini;
        }
        if (combined.Contains("gpt") || combined.Contains("codex") || combined.Contains("openai") || combined.Contains("o3") || combined.Contains("o4") || agent.Driver == DriverType.CodexCLI)
        {
            return ModelBrand.Openai;
        }
        if (combined.Contains("deepseek"))
        {
            return ModelBrand.Deepseek;
        }
        if (combined.Contains("minimax") || combined.Contains("abab") || combined.Contains("m4"))
        {
            return ModelBrand.Minimax;
        }
        if (combined.Contains("qwen") || combined.Contains("tongyi"))
        {
            return ModelBrand.Qwen;
        }
        if (combined.Contains("kimi") || combined.Contains("moonshot"))
        {
            return ModelBrand.Kimi;
        }
        return ModelBrand.Generic;
    }
}
