using System.ComponentModel;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Win32;

namespace CrackCrew.Core;

/// <summary>
/// Mixed Chinese/English word segmentation.
///
/// The macOS build delegates to Apple's NLTokenizer. Windows has no inbox dictionary segmenter,
/// so CJK runs are emitted as overlapping character bigrams (the standard dictionary-free bigram
/// model) and Latin/digit runs as whole words. Indexing and querying share this function, so the
/// choice is self-consistent.
/// </summary>
public static class NlTokenizer
{
    private enum RunKind { None, Latin, Cjk }

    private static bool IsCjk(char value) => value is >= '\u3400' and <= '\u9FFF'
        or >= '\uF900' and <= '\uFAFF' or >= '\u3040' and <= '\u30FF' or >= '\uAC00' and <= '\uD7AF';

    private static bool IsKana(char value) => value is >= '\u3040' and <= '\u30FF';

    private static bool IsHan(char value) => value is >= '\u3400' and <= '\u9FFF' or >= '\uF900' and <= '\uFAFF';

    private static bool IsApostrophe(char value) => value is '\'' or '\u2019';

    private static bool IsCombiningMark(char value) => char.GetUnicodeCategory(value) is UnicodeCategory.NonSpacingMark
        or UnicodeCategory.SpacingCombiningMark;

    private static RunKind Classify(string element, RunKind current, bool hasBuffer)
    {
        var first = element[0];
        if (IsCjk(first))
        {
            return RunKind.Cjk;
        }
        if (char.IsLetterOrDigit(first) || first == '_') return RunKind.Latin;
        if (hasBuffer && current == RunKind.Latin && (IsApostrophe(first) || IsCombiningMark(first))) return RunKind.Latin;
        return RunKind.None;
    }

    /// Enumerates raw word tokens: not lowercased, punctuation not trimmed (callers do both, as before).
    public static IEnumerable<string> EnumerateWords(string text)
    {
        if (string.IsNullOrEmpty(text)) yield break;

        var buffer = new List<string>();
        var kind = RunKind.None;
        var kindOfFirst = RunKind.None;

        var elements = StringInfo.GetTextElementEnumerator(text);
        while (elements.MoveNext())
        {
            var element = (string)elements.Current;
            var next = Classify(element, kind, buffer.Count > 0);
            var kanaBoundary = buffer.Count > 0 && next == RunKind.Cjk && kind == RunKind.Cjk
                && IsKana(element[0]) != IsKana(buffer[0][0]);
            if (next == RunKind.None || (buffer.Count > 0 && (next != kind || kanaBoundary)))
            {
                foreach (var token in Emit(buffer, kind)) yield return token;
                buffer.Clear();
                kind = RunKind.None;
            }
            if (next == RunKind.None) continue;

            if (buffer.Count == 0) kindOfFirst = next;
            buffer.Add(element);
            kind = next;
        }

        foreach (var token in Emit(buffer, kind)) yield return token;
    }

    private static IEnumerable<string> Emit(List<string> buffer, RunKind kind)
    {
        if (buffer.Count == 0) yield break;
        var run = string.Concat(buffer);
        if (kind == RunKind.Latin)
        {
            yield return run;
            yield break;
        }

        if (run.Length == 1)
        {
            yield return run;
            yield break;
        }
        for (var index = 0; index + 1 < run.Length; index++)
        {
            yield return run.Substring(index, 2);
        }
    }

    /// <summary>
    /// Lowercased word/bigram tokens using the acceptance rule the Swift engine applies on top of
    /// NLTokenizer: length >= 2, or a single Han character.
    /// </summary>
    public static List<string> ExtractTokens(string text, int limit = 160)
    {
        var trimmed = text.Trim();
        var tokens = new List<string>();
        if (trimmed.Length == 0) return tokens;

        foreach (var token in EnumerateWords(trimmed))
        {
            var cleaned = new string(token.ToLowerInvariant()
                .Where(character => !char.IsPunctuation(character) && !char.IsWhiteSpace(character))
                .ToArray());
            if (cleaned.Length >= 2 || (cleaned.Length == 1 && IsHan(cleaned[0])))
            {
                tokens.Add(cleaned);
            }

            if (tokens.Count >= limit) break;
        }
        return tokens;
    }
}

/// <summary>Text helpers replacing small Foundation conveniences used across the core.</summary>
public static class TextExtensions
{
    /// `String(decoding: data, as: UTF8.self)` — invalid bytes become U+FFFD.
    ///
    /// The CLI hosts on Chinese Windows do not all speak UTF-8: PowerShell writes redirected pipes
    /// in the console OEM codepage (GBK, 936 on zh-CN), which the lenient UTF-8 decode would turn
    /// into U+FFFD soup. When the UTF-8 pass produced replacement characters, retry with the OEM
    /// codepage and keep whichever decode lost fewer characters. `CodePagesEncodingProvider` is
    /// registered at startup for exactly this.
    public static string LenientUtf8(this byte[] data)
    {
        var utf8 = Encoding.UTF8.GetString(data);
        if (!utf8.Contains('\uFFFD')) return utf8;
        try
        {
            // The machine's OEM code page — the console codepage redirected child output is written
            // in (936 on zh-CN). The per-culture value can disagree with the machine locale.
            var oem = Encoding.GetEncoding((int)Native.GetOEMCP()).GetString(data);
            if (CountReplacements(oem) < CountReplacements(utf8)) return oem;
        }
        catch
        {
            // No codepage provider in this process (bare console without the registration) — keep
            // the UTF-8 pass.
        }
        return utf8;
    }

    private static int CountReplacements(string text)
    {
        var count = 0;
        foreach (var ch in text) if (ch == '\uFFFD') count++;
        return count;
    }

    /// Swift `lowercased()`.
    public static string Lowercased(this string text) => text.ToLowerInvariant();

    /// Swift `hasPrefix`.
    public static bool HasPrefix(this string text, string prefix) => text.StartsWith(prefix, StringComparison.Ordinal);

    /// Swift `hasSuffix`.
    public static bool HasSuffix(this string text, string suffix) => text.EndsWith(suffix, StringComparison.Ordinal);
}

/// <summary>
/// Incremental UTF-8 decoding for byte streams that may split a multi-byte character between reads.
/// (`String(decoding:as:)` on raw chunks would emit U+FFFD at every split.)
/// </summary>
public sealed class Utf8ChunkDecoder
{
    private readonly Decoder _decoder = Encoding.UTF8.GetDecoder();

    public string Decode(byte[] data, int count)
    {
        var chars = new char[Encoding.UTF8.GetMaxCharCount(count)];
        var written = _decoder.GetChars(data.AsSpan(0, count), chars.AsSpan(), flush: false);
        return new string(chars, 0, written);
    }

    public string Flush()
    {
        var chars = new char[Encoding.UTF8.GetMaxCharCount(0)];
        var written = _decoder.GetChars(ReadOnlySpan<byte>.Empty, chars.AsSpan(), flush: true);
        return new string(chars, 0, written);
    }
}

/// <summary>SHA-256 helpers replacing CryptoKit usage.</summary>
public static class Hashing
{
    /// Lowercase hex digest of UTF-8 text.
    public static string Sha256Hex(string text) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(text))).ToLowerInvariant();

    /// Lowercase hex digest.
    public static string Sha256Hex(byte[] data) => Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();

    /// Uppercase hex digest (`SHA256.hash(data:).description` in Swift is persisted in a few signatures).
    public static string Sha256HexUpper(string text) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(text)));
}

/// <summary>Per-user secret storage. The macOS build uses the Keychain; Windows uses DPAPI.</summary>
public static class SecretStore
{
    private static readonly object Gate = new();

    private static string StoreDirectory => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "CrackCrew", "secrets");

    private static string FilePath(string service, string account)
        => Path.Combine(StoreDirectory, Hashing.Sha256Hex(service + "\u001F" + account) + ".bin");

    /// Returns the stored secret, or null when there is none or it cannot be decrypted.
    public static byte[]? TryGet(string service, string account)
    {
        lock (Gate)
        {
            var path = FilePath(service, account);
            if (!File.Exists(path)) return null;
            try
            {
                return Unprotect(File.ReadAllBytes(path));
            }
            catch
            {
                return null;
            }
        }
    }

    public static void Set(string service, string account, byte[] value)
    {
        lock (Gate)
        {
            System.IO.Directory.CreateDirectory(StoreDirectory);
            var path = FilePath(service, account);
            File.WriteAllBytes(path + ".tmp", Protect(value));
            File.Move(path + ".tmp", path, overwrite: true);
        }
    }

    public static void Delete(string service, string account)
    {
        lock (Gate)
        {
            var path = FilePath(service, account);
            if (File.Exists(path)) File.Delete(path);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Blob
    {
        public int Size;
        public IntPtr Data;
    }

    private const uint CryptProtectUiForbidden = 0x1;

    private static Blob ToBlob(byte[] value)
    {
        var pointer = Marshal.AllocHGlobal(Math.Max(1, value.Length));
        if (value.Length > 0) Marshal.Copy(value, 0, pointer, value.Length);
        return new Blob { Size = value.Length, Data = pointer };
    }

    private static byte[] Protect(byte[] value)
    {
        var input = ToBlob(value);
        var output = new Blob();
        try
        {
            if (!CryptProtectData(ref input, null, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, CryptProtectUiForbidden, ref output))
            {
                throw new InvalidOperationException("无法加密保存凭证。", new Win32Exception(Marshal.GetLastWin32Error()));
            }
            return CopyOutput(output);
        }
        finally
        {
            Marshal.FreeHGlobal(input.Data);
            if (output.Data != IntPtr.Zero) Marshal.FreeHGlobal(output.Data);
        }
    }

    private static byte[] Unprotect(byte[] value)
    {
        var input = ToBlob(value);
        var output = new Blob();
        try
        {
            if (!CryptUnprotectData(ref input, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, CryptProtectUiForbidden, ref output))
            {
                throw new InvalidOperationException("无法读取已保存的凭证。", new Win32Exception(Marshal.GetLastWin32Error()));
            }
            return CopyOutput(output);
        }
        finally
        {
            Marshal.FreeHGlobal(input.Data);
            if (output.Data != IntPtr.Zero) Marshal.FreeHGlobal(output.Data);
        }
    }

    private static byte[] CopyOutput(Blob output)
    {
        var bytes = new byte[output.Size];
        Marshal.Copy(output.Data, bytes, 0, output.Size);
        return bytes;
    }

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptProtectData(ref Blob input, string? description, IntPtr entropy, IntPtr reserved,
        IntPtr prompt, uint flags, ref Blob output);

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptUnprotectData(ref Blob input, IntPtr description, IntPtr entropy, IntPtr reserved,
        IntPtr prompt, uint flags, ref Blob output);
}

/// <summary>System proxy settings (replaces CFNetworkCopySystemProxySettings).</summary>
public sealed record SystemProxySettings(string? HttpHost, int HttpPort, string? HttpsHost, int HttpsPort, string? SocksHost, int SocksPort)
{
    public bool HasAny => HttpHost is not null || HttpsHost is not null || SocksHost is not null;
}

public static class SystemProxy
{
    private const string InternetSettings = @"Software\Microsoft\Windows\CurrentVersion\Internet Settings";

    public static SystemProxySettings? Query()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(InternetSettings);
            if (key is null) return null;
            var enabled = key.GetValue("ProxyEnable") is int flag && flag == 1;
            var server = key.GetValue("ProxyServer") as string;
            if (!enabled || string.IsNullOrWhiteSpace(server)) return null;

            var entries = server.Split(';', StringSplitOptions.RemoveEmptyEntries);
            var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (entries.Length == 1 && !entries[0].Contains('='))
            {
                map["http"] = entries[0];
                map["https"] = entries[0];
            }
            else
            {
                foreach (var entry in entries)
                {
                    var parts = entry.Split('=', 2);
                    if (parts.Length == 2) map[parts[0].Trim()] = parts[1].Trim();
                }
            }

            (string Host, int Port)? Resolve(string scheme) => map.TryGetValue(scheme, out var value) && TrySplit(value, out var host, out var port)
                ? (host, port)
                : null;

            var http = Resolve("http");
            var https = Resolve("https");
            var socks = Resolve("socks");
            return new SystemProxySettings(
                http?.Host, http?.Port ?? 0,
                https?.Host, https?.Port ?? 0,
                socks?.Host, socks?.Port ?? 0);
        }
        catch
        {
            return null;
        }
    }

    private static bool TrySplit(string value, out string host, out int port)
    {
        host = "";
        port = 0;
        var separator = value.LastIndexOf(':');
        if (separator <= 0) return false;
        host = value[..separator];
        return int.TryParse(value[(separator + 1)..], out port) && host.Length > 0;
    }
}

/// <summary>
/// Keeps the system awake while watchdog runs are in flight, replacing
/// ProcessInfo.beginActivity(.idleSystemSleepDisabled). The power request is thread-scoped on Windows,
/// so it is held by a dedicated thread for the lifetime of the returned lease.
/// </summary>
public static class PowerManagement
{
    private const uint ES_CONTINUOUS = 0x80000000;
    private const uint ES_SYSTEM_REQUIRED = 0x00000001;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint SetThreadExecutionState(uint esFlags);

    public static IDisposable BeginActivity()
    {
        var release = new ManualResetEventSlim(false);
        var started = new ManualResetEventSlim(false);
        var thread = new Thread(() =>
        {
            SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED);
            started.Set();
            release.Wait();
            SetThreadExecutionState(ES_CONTINUOUS);
        }) { IsBackground = true, Name = "CrackCrew.PowerAssertion" };
        thread.Start();
        started.Wait(TimeSpan.FromSeconds(2));
        return new Lease(release);
    }

    private sealed class Lease(ManualResetEventSlim release) : IDisposable
    {
        private int _disposed;

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) == 0) release.Set();
        }
    }
}
