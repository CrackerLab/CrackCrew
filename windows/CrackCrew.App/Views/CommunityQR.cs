using System.IO;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace CrackCrew.App.Views;

/// <summary>
/// `loadCommunityQRImage(named:)` — the community feedback QR cards. The images ship with the app
/// as compiled-in resources (`Resources/Community/*.png` → `Assets/Community/*.png`); a file
/// fallback next to the sources keeps development runs working.
/// </summary>
public static class CommunityQR
{
    public static ImageSource? Load(string name)
    {
        if (LoadPackImage($"Assets/Community/{name}.png") is { } packed) return packed;
        return LoadFileImage(name);
    }

    /// <summary>The 84pt app icon of the About tab (`NSApp.applicationIconImage`).</summary>
    public static ImageSource? LoadAppIcon()
    {
        try
        {
            var uri = new Uri("pack://application:,,,/Assets/CrackCrew.ico", UriKind.Absolute);
            var streamInfo = System.Windows.Application.GetResourceStream(uri);
            if (streamInfo is null) return null;
            using var stream = streamInfo.Stream;
            var decoder = new IconBitmapDecoder(stream, BitmapCreateOptions.None, BitmapCacheOption.OnLoad);
            return decoder.Frames.OrderByDescending(frame => frame.Width).FirstOrDefault();
        }
        catch
        {
            return null;
        }
    }

    private static ImageSource? LoadPackImage(string relativePath)
    {
        try
        {
            var uri = new Uri("pack://application:,,,/" + relativePath, UriKind.Absolute);
            var streamInfo = System.Windows.Application.GetResourceStream(uri);
            if (streamInfo is null) return null;
            using var stream = streamInfo.Stream;
            var decoder = new PngBitmapDecoder(stream, BitmapCreateOptions.None, BitmapCacheOption.OnLoad);
            return decoder.Frames.FirstOrDefault();
        }
        catch
        {
            return null;
        }
    }

    private static ImageSource? LoadFileImage(string name)
    {
        // Walk up from the executable (bin/Debug/net8.0-windows) to the checkout root, where the
        // shared Resources/Community directory lives next to the macOS sources.
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        for (var hop = 0; hop < 8 && directory is not null; hop++)
        {
            var candidate = Path.Combine(directory.FullName, "Resources", "Community", name + ".png");
            if (File.Exists(candidate))
            {
                try
                {
                    var decoder = new PngBitmapDecoder(new Uri(candidate), BitmapCreateOptions.None, BitmapCacheOption.OnLoad);
                    return decoder.Frames.FirstOrDefault();
                }
                catch
                {
                    return null;
                }
            }
            directory = directory.Parent;
        }
        return null;
    }
}
