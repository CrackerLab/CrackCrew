using System.Globalization;
using System.Text;

namespace CrackCrew.Core;

/// <summary>Path helpers carrying over the Foundation URL conveniences used by the Swift core.</summary>
public static class Paths
{
    /// `appendingPathComponent` — joins and normalises separators.
    public static string Append(string root, params string[] components) => Path.Combine([root, .. components]);

    /// `deletingLastPathComponent`
    public static string Parent(string path) => Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(path)) ?? "";

    /// `lastPathComponent`
    public static string FileName(string path) => Path.GetFileName(Path.TrimEndingDirectorySeparator(path));

    /// `pathExtension` without the dot.
    public static string Extension(string path)
    {
        var extension = Path.GetExtension(path);
        return extension.StartsWith('.') ? extension[1..] : extension;
    }

    public static bool HasPathExtension(string path) => Path.GetExtension(path).Length > 0;

    /// `stringByDeletingPathExtension`
    public static string WithoutExtension(string path) => Path.ChangeExtension(path, null) ?? path;

    /// `homeDirectoryForCurrentUser`
    public static string Home => Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

    /// `temporaryDirectory`
    public static string Temporary => Path.GetTempPath();

    /// `resourceKey.sizeKey` in bytes, or null when the item does not exist.
    public static long? FileSize(string path)
    {
        try
        {
            var info = new FileInfo(path);
            return info.Exists ? info.Length : null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            return null;
        }
    }

    public static bool IsDirectory(string path)
    {
        try
        {
            return Directory.Exists(path);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            return false;
        }
    }

    /// <summary>
    /// `resolvingSymlinksInPath`: resolves every reparse point (symlink / junction) along the path.
    /// Components that do not exist yet are kept as written.
    /// </summary>
    public static string RealPath(string path)
    {
        var full = Path.GetFullPath(path);
        var root = Path.GetPathRoot(full) ?? "";
        var current = root;
        foreach (var segment in full[root.Length..].Split(Path.DirectorySeparatorChar, StringSplitOptions.RemoveEmptyEntries))
        {
            var candidate = Path.Combine(current, segment);
            try
            {
                var info = new FileInfo(candidate);
                if (info.Exists)
                {
                    var resolved = info.ResolveLinkTarget(returnFinalTarget: true);
                    if (resolved is not null) candidate = resolved.FullName;
                }
                else
                {
                    var directory = new DirectoryInfo(candidate);
                    var resolved = directory.ResolveLinkTarget(returnFinalTarget: true);
                    if (resolved is not null) candidate = resolved.FullName;
                }
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
            {
            }
            current = candidate;
        }
        return Path.TrimEndingDirectorySeparator(current);
    }

    /// Swift `path.hasPrefix(prefix + "/")` on relative POSIX paths. File-card and checkpoint paths
    /// are always stored with `/` regardless of platform; use this for those, not `StartsWith` on
    /// native separators.
    public static bool HasPathPrefix(string path, string prefix) =>
        path.StartsWith(prefix.TrimEnd('/') + "/", StringComparison.Ordinal);

    /// Splits a stored `/`-separated relative path into its segments.
    public static string[] Segments(string path) => path.Split('/', StringSplitOptions.RemoveEmptyEntries);
}

/// <summary>
/// Character (grapheme-cluster) based string helpers. Swift counts and slices `String` by
/// characters; `Substring` counts UTF-16 units and can split an emoji or a CJK extension character.
/// Use these wherever the Swift code says `prefix(`, `suffix(`, `count`, or `dropFirst(` on user text.
/// </summary>
public static class Text
{
    /// `string.count`
    public static int Count(string? text)
    {
        if (string.IsNullOrEmpty(text)) return 0;
        var enumerator = StringInfo.GetTextElementEnumerator(text);
        var count = 0;
        while (enumerator.MoveNext()) count++;
        return count;
    }

    /// `string.prefix(n)`
    public static string Prefix(string? text, int length)
    {
        if (string.IsNullOrEmpty(text) || length <= 0) return "";
        var builder = new StringBuilder(text.Length);
        foreach (var element in Elements(text)) { if (length-- == 0) break; builder.Append(element); }
        return builder.ToString();
    }

    /// `string.suffix(n)`
    public static string Suffix(string? text, int length)
    {
        if (string.IsNullOrEmpty(text) || length <= 0) return "";
        var items = Elements(text).ToList();
        return string.Concat(items.Skip(Math.Max(0, items.Count - length)));
    }

    /// `string.dropFirst(n)`
    public static string DropFirst(string? text, int count)
    {
        if (string.IsNullOrEmpty(text) || count <= 0) return text ?? "";
        var builder = new StringBuilder(text.Length);
        var skipped = 0;
        foreach (var element in Elements(text))
        {
            if (skipped < count) { skipped++; continue; }
            builder.Append(element);
        }
        return builder.ToString();
    }

    /// <summary>`String(reflecting:)` — a quoted, escaped rendering, e.g. for file paths in prompts.</summary>
    public static string Reflect(string? text) => System.Text.Json.JsonSerializer.Serialize(text ?? "");

    /// `String(format:)` with an invariant culture, so numbers never pick up a locale's separators.
    public static string Format(IFormatProvider? provider, string format, params object[] arguments)
        => string.Format(provider ?? CultureInfo.InvariantCulture, format, arguments);

    public static string Fixed(double value, int decimals) =>
        value.ToString("F" + decimals, CultureInfo.InvariantCulture);

    /// Swift `Double` → `Int` truncation helpers.
    public static int Int(double value) => (int)value;

    private static IEnumerable<string> Elements(string text)
    {
        var enumerator = StringInfo.GetTextElementEnumerator(text);
        while (enumerator.MoveNext()) yield return (string)enumerator.Current;
    }
}

/// <summary>Swift `Date` ↔ `DateInterval` conveniences on top of <see cref="DateTimeOffset"/>.</summary>
public static class Dates
{
    public static DateTimeOffset Now => DateTimeOffset.Now;

    /// `Date().timeIntervalSince1970`
    public static double UnixSeconds(this DateTimeOffset value) => value.ToUnixTimeMilliseconds() / 1000.0;

    /// `Date(timeIntervalSince1970:)`
    public static DateTimeOffset FromUnixSeconds(double seconds) => DateTimeOffset.FromUnixTimeMilliseconds((long)(seconds * 1000));

    /// `Date().addingTimeInterval(_:)`
    public static DateTimeOffset Adding(this DateTimeOffset value, double seconds) => value.AddSeconds(seconds);

    /// `date.timeIntervalSince(other)`
    public static double Since(this DateTimeOffset value, DateTimeOffset other) => (value - other).TotalSeconds;

    /// True when `later` is strictly after `earlier` (`later > earlier` on Date).
    public static bool IsAfter(this DateTimeOffset value, DateTimeOffset other) => value > other;

    /// `Date.ISO8601FormatString` / `ISO8601DateFormatter` output — always UTC: the trailing Z is a
    /// real zone marker, so convert first (formatting `DateTimeOffset.Now` verbatim would label the
    /// local wall clock as UTC, shifting every legacy-payload repair by the UTC offset).
    public static string Iso8601(this DateTimeOffset value)
        => value.ToUniversalTime().ToString("yyyy'-'MM'-'dd'T'HH':'mm':'ss'Z'", CultureInfo.InvariantCulture);

    public static DateTimeOffset StartOfDay(this DateTimeOffset value) => new(value.Year, value.Month, value.Day, 0, 0, 0, value.Offset);
}
