using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using CrackCrew.Core;

namespace CrackCrew.App;

/// <summary>Appearance Mode (System / Light / Dark) — `AppAppearanceMode` in GlassTheme.swift.</summary>
public enum AppAppearanceMode
{
    System,
    Light,
    Dark
}

public partial class App : Application
{
    public const string StorageKey = "appearance";

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        // CLI tools print GBK on Chinese Windows; make that decodable without extra packages.
        Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);

        // The orchestrator store is main-actor confined in Swift; on Windows that is the dispatcher.
        MainActor.Configure(new DispatcherSynchronizationContext());

        LoadAppearance().Apply();

        // TEMPORARY shell until the orchestrator store and the real main window are ported.
        var window = new Views.MainWindowView();
        window.Show();

        // Development aid: CRACKCREW_SCREENSHOT=<png> renders the window to a file and exits, so the
        // UI can be inspected from automation without depending on what is in the foreground.
        var screenshot = Environment.GetEnvironmentVariable("CRACKCREW_SCREENSHOT");
        if (!string.IsNullOrEmpty(screenshot))
        {
            window.Dispatcher.BeginInvoke(DispatcherPriority.ApplicationIdle, () =>
            {
                window.UpdateLayout();
                var content = (FrameworkElement)window.Content;
                var width = (int)Math.Ceiling(content.ActualWidth * 1.5);
                var height = (int)Math.Ceiling(content.ActualHeight * 1.5);
                var bitmap = new System.Windows.Media.Imaging.RenderTargetBitmap(width, height, 144, 144, System.Windows.Media.PixelFormats.Pbgra32);
                bitmap.Render(content);
                var encoder = new System.Windows.Media.Imaging.PngBitmapEncoder();
                encoder.Frames.Add(System.Windows.Media.Imaging.BitmapFrame.Create(bitmap));
                using var stream = System.IO.File.Create(screenshot);
                encoder.Save(stream);
                Console.WriteLine("acrylic supported: " + AcrylicWindow.IsSupported + ", rendered " + width + "x" + height);
                Shutdown();
            });
        }
    }

    public static AppAppearanceMode LoadAppearance()
    {
        var saved = CrackCrew.App.Properties.Settings.Default.Appearance;
        return saved is "Light" or "Dark" or "System" ? Enum.Parse<AppAppearanceMode>(saved) : AppAppearanceMode.System;
    }

    public static void SaveAppearance(AppAppearanceMode mode)
    {
        CrackCrew.App.Properties.Settings.Default.Appearance = mode.ToString();
        CrackCrew.App.Properties.Settings.Default.Save();
    }
}

public static class AppAppearanceModeExtensions
{
    public static string DisplayName(this AppAppearanceMode mode) => mode switch
    {
        AppAppearanceMode.System => "跟随系统",
        AppAppearanceMode.Light => "浅色模式",
        _ => "深色模式"
    };

    /// The scheme in effect right now (resolves "follow the system").
    public static bool IsDark(this AppAppearanceMode mode) => mode switch
    {
        AppAppearanceMode.Light => false,
        AppAppearanceMode.Dark => true,
        _ => System.Windows.SystemParameters.HighContrast
            ? false
            : IsSystemDark()
    };

    public static void Apply(this AppAppearanceMode mode)
    {
        var dictionaries = Application.Current.Resources.MergedDictionaries;
        var theme = new ResourceDictionary
        {
            Source = new Uri(mode.IsDark() ? "Themes/Dark.xaml" : "Themes/Light.xaml", UriKind.Relative)
        };
        // Index 0 is the theme by construction (see App.xaml).
        if (dictionaries.Count > 0) dictionaries[0] = theme;
        else dictionaries.Add(theme);
    }

    private static bool IsSystemDark()
    {
        try
        {
            const string key = @"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize";
            using var registry = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(key);
            return registry?.GetValue("AppsUseLightTheme") is int value && value == 0;
        }
        catch
        {
            return false;
        }
    }
}
