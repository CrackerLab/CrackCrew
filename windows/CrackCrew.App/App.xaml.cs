using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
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

    /// The one `@StateObject private var store` of GlassCrewApp, shared by every view.
    public static OrchestratorStore Store { get; private set; } = null!;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        // CLI tools print GBK on Chinese Windows; make that decodable without extra packages.
        Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);

        // The orchestrator store is main-actor confined in Swift; on Windows that is the dispatcher.
        // Capture the context WPF has already installed on this (UI) thread: a freshly constructed
        // DispatcherSynchronizationContext instance never compares equal to the installed one, so
        // `MainActor.IsCurrent` would stay false and every UI-thread Post would defer a frame.
        MainActor.Configure(SynchronizationContext.Current ?? new DispatcherSynchronizationContext());

        LoadAppearance().Apply();

        // Development aid: CRACKCREW_SCREENSHOT=<png> renders a window to a file and exits, so the UI
        // can be inspected from automation. A GUI app has no console, so an unhandled failure on the
        // UI thread lands next to the image as `<png>.err`.
        var screenshot = Environment.GetEnvironmentVariable("CRACKCREW_SCREENSHOT");
        if (!string.IsNullOrEmpty(screenshot))
        {
            DispatcherUnhandledException += (_, failure) =>
            {
                System.IO.File.WriteAllText(screenshot + ".err", failure.Exception.ToString());
                Shutdown(1);
            };
        }

        // CRACKCREW_PREVIEW=<name> opens a view against an empty fixture profile instead of the user's.
        var preview = Environment.GetEnvironmentVariable("CRACKCREW_PREVIEW");
        if (!string.IsNullOrEmpty(preview))
        {
            var fixture = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "cc-preview-" + Guid.NewGuid().ToString("N")[..8]);
            System.IO.Directory.CreateDirectory(fixture);
            var workspace = new WorkspaceManager(fixture);
            Store = new OrchestratorStore(workspace, new GalaxyRAGEngine(workspace.RootURL), CLIRunner.Shared,
                skipAutomaticDiscovery: true);
            Previews.Show(preview, Store, screenshot);
            return;
        }

        Store = new OrchestratorStore();
        CrewNotifications.StorageFailure += notice => Store.UpdateStorageStatus(notice);

        var window = new Views.MainWindowView(Store);
        window.Show();
    }

    /// Development aid: renders `window` to `path` once loaded and exits, so the UI can be inspected
    /// from automation without depending on what is in the foreground.
    public static void Screenshot(Window window, string? path, string what)
    {
        if (string.IsNullOrEmpty(path)) return;
        // A GUI app has no console to report to: a failure lands next to the image as `<path>.err`.
        window.Dispatcher.UnhandledException += (_, failure) =>
        {
            System.IO.File.WriteAllText(path + ".err", failure.Exception.ToString());
            Application.Current.Shutdown(1);
        };
        window.Dispatcher.BeginInvoke(DispatcherPriority.ApplicationIdle, () =>
        {
            try
            {
                window.UpdateLayout();
                var content = (FrameworkElement)window.Content;
                var width = (int)Math.Ceiling(content.ActualWidth * 1.5);
                var height = (int)Math.Ceiling(content.ActualHeight * 1.5);
                var bitmap = new System.Windows.Media.Imaging.RenderTargetBitmap(width, height, 144, 144, PixelFormats.Pbgra32);
                bitmap.Render(content);
                var encoder = new System.Windows.Media.Imaging.PngBitmapEncoder();
                encoder.Frames.Add(System.Windows.Media.Imaging.BitmapFrame.Create(bitmap));
                using var stream = System.IO.File.Create(path);
                encoder.Save(stream);
            }
            catch (Exception error)
            {
                System.IO.File.WriteAllText(path + ".err", error.ToString());
            }
            Application.Current.Shutdown();
        });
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

/// <summary>
/// Preview windows for single views, opened with CRACKCREW_PREVIEW=&lt;name&gt;. A view contributes
/// its preview as a <c>public static class Preview&lt;Name&gt;</c> with
/// <c>public static bool TryShow(string name, OrchestratorStore store, string? screenshot)</c>;
/// <see cref="Show"/> asks each of them in turn. Previews run against an empty fixture profile.
/// </summary>
public static partial class Previews
{
    public static void Show(string name, OrchestratorStore store, string? screenshot)
    {
        foreach (var type in typeof(Previews).Assembly.GetTypes())
        {
            if (!type.IsClass || !type.IsAbstract || !type.IsSealed || !type.Name.StartsWith("Preview", StringComparison.Ordinal)) continue;
            var handler = type.GetMethod("TryShow", System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Static,
                [typeof(string), typeof(OrchestratorStore), typeof(string)]);
            if (handler?.Invoke(null, [name, store, screenshot]) is true) return;
        }
        MessageBox.Show("Unknown CRACKCREW_PREVIEW '" + name + "'.");
        Application.Current.Shutdown();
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
