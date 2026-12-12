using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;

namespace CrackCrew.App.Views;

/// <summary>
/// Stand-in for Swift `AttributedString(markdown:, options: .inlineOnlyPreservingWhitespace)` — the
/// message-body renderer. Only inline styles are interpreted (strong, emphasis, code, strikethrough,
/// links); block syntax keeps its literal text and whitespace, exactly like the macOS build. The
/// runs of a source text are parsed once and cached (the NSCache of 160 formatted messages); the
/// WPF inlines themselves are rebuilt per use because one `Inline` cannot live in two TextBlocks.
/// </summary>
public static class MarkdownText
{
    private sealed record Segment(string Content, bool Bold, bool Italic, bool Code, bool Strike, string? Link)
    {
        public bool Matches(bool bold, bool italic, bool code, bool strike, string? link)
            => Bold == bold && Italic == italic && Code == code && Strike == strike && Link == link;
    }

    private static readonly Dictionary<string, IReadOnlyList<Segment>> Cache = [];
    private const int CacheLimit = 160; // NSCache.countLimit of the Swift build

    private static IReadOnlyList<Segment> Parsed(string text)
    {
        if (Cache.TryGetValue(text, out var hit)) return hit;
        var runs = Parse(text, 0, text.Length, false, false, false, false, null);
        if (Cache.Count >= CacheLimit) Cache.Clear();
        Cache[text] = runs;
        return runs;
    }

    /// <summary>
    /// `Text(markdownAttributed(...))` — a wrapping TextBlock with the parsed styles applied.
    /// `lineSpacing` is the Swift `.lineSpacing(...)` extra; sizes are the Swift point values.
    /// </summary>
    public static TextBlock Build(string text, double size, FontWeight weight, Brush brush, double lineSpacing = 0)
    {
        var block = new TextBlock
        {
            TextWrapping = TextWrapping.Wrap,
            FontSize = size,
            FontWeight = weight,
            Foreground = brush
        };
        if (lineSpacing > 0)
        {
            block.LineHeight = size * 1.33 + lineSpacing;
            block.LineStackingStrategy = LineStackingStrategy.BlockLineHeight;
        }
        foreach (var run in Parsed(text)) block.Inlines.Add(InlineFor(run, size, weight, brush));
        return block;
    }

    private static Inline InlineFor(Segment run, double size, FontWeight weight, Brush brush)
    {
        if (run.Link is { } link)
        {
            // A styled run inside a TextBlock: the SwiftUI link renders in the accent color and opens
            // the URL; WPF gives the same behaviour through Hyperlink.
            var hyperlink = new Hyperlink(new System.Windows.Documents.Run(run.Content))
            {
                FontSize = size,
                Foreground = ViewKit.Brush("AppleBlueBrush"),
                TextDecorations = TextDecorations.Underline,
                Cursor = Cursors.Hand
            };
            if (weight == FontWeights.Bold) hyperlink.FontWeight = FontWeights.Bold;
            if (Uri.TryCreate(link, UriKind.Absolute, out var uri)) hyperlink.NavigateUri = uri;
            hyperlink.RequestNavigate += (_, args) =>
            {
                try
                {
                    System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
                    {
                        FileName = args.Uri.AbsoluteUri,
                        UseShellExecute = true
                    });
                }
                catch
                {
                    // The macOS link simply fails to open when the URL is invalid; stay quiet.
                }
            };
            return hyperlink;
        }

        var inline = new System.Windows.Documents.Run(run.Content) { FontSize = size, Foreground = brush };
        if (run.Code)
        {
            inline.FontFamily = new FontFamily("Cascadia Mono, Consolas, Courier New");
            inline.Background = ViewKit.Brush("SubtlePillFillBrush");
        }
        if (run.Bold) inline.FontWeight = FontWeights.Bold;
        if (run.Italic) inline.FontStyle = FontStyles.Italic;
        if (run.Strike) inline.TextDecorations = TextDecorations.Strikethrough;
        return inline;
    }

    // MARK: - Parser

    private static IReadOnlyList<Segment> Parse(string text, int start, int end,
        bool bold, bool italic, bool code, bool strike, string? link)
    {
        var runs = new List<Segment>();
        var literal = new StringBuilder();
        void Flush()
        {
            if (literal.Length == 0) return;
            Append(runs, literal.ToString(), bold, italic, code, strike, link);
            literal.Clear();
        }

        var index = start;
        while (index < end)
        {
            var current = text[index];
            if (current == '\\' && index + 1 < end && "\\`*_~[".Contains(text[index + 1]))
            {
                literal.Append(text[index + 1]);
                index += 2;
                continue;
            }
            if (current == '`')
            {
                var close = FindMarker(text, index + 1, end, "`");
                if (close < 0)
                {
                    literal.Append(current);
                    index++;
                    continue;
                }
                Flush();
                var inner = text[(index + 1)..close];
                if (inner.Length > 0) runs.Add(new Segment(inner, bold, italic, true, strike, link));
                index = close + 1;
                continue;
            }
            if (current == '[')
            {
                var (label, url, after) = ParseLink(text, index, end);
                if (label is null)
                {
                    literal.Append(current);
                    index++;
                    continue;
                }
                Flush();
                runs.AddRange(Parse(text, index + 1, index + label.Length + 1, bold, italic, code, strike, url));
                index = after;
                continue;
            }
            if (current == '~' && Peek(text, index, end) == '~')
            {
                var close = FindMarker(text, index + 2, end, "~~");
                if (close < 0)
                {
                    literal.Append("~~");
                    index += 2;
                    continue;
                }
                Flush();
                runs.AddRange(Parse(text, index + 2, close, bold, italic, code, true, link));
                index = close + 2;
                continue;
            }
            if ((current == '*' || current == '_') && Peek(text, index, end) == current)
            {
                var close = FindMarker(text, index + 2, end, text.Substring(index, 2));
                if (close < 0)
                {
                    literal.Append(current).Append(current);
                    index += 2;
                    continue;
                }
                Flush();
                runs.AddRange(Parse(text, index + 2, close, true, italic, code, strike, link));
                index = close + 2;
                continue;
            }
            if (current == '*' || current == '_')
            {
                var close = FindMarker(text, index + 1, end, text[index..(index + 1)]);
                if (close < 0)
                {
                    literal.Append(current);
                    index++;
                    continue;
                }
                Flush();
                runs.AddRange(Parse(text, index + 1, close, bold, true, code, strike, link));
                index = close + 1;
                continue;
            }
            literal.Append(current);
            index++;
        }
        Flush();
        return runs;
    }

    private static void Append(List<Segment> runs, string content, bool bold, bool italic, bool code, bool strike, string? link)
    {
        if (runs.Count > 0 && runs[^1].Matches(bold, italic, code, strike, link))
        {
            runs[^1] = runs[^1] with { Content = runs[^1].Content + content };
        }
        else
        {
            runs.Add(new Segment(content, bold, italic, code, strike, link));
        }
    }

    /// Looks for the closer on the same line only; inline styles never cross a paragraph break.
    private static int FindMarker(string text, int start, int end, string marker)
    {
        for (var index = start; index < end; index++)
        {
            if (text[index] == '\n') return -1;
            if (index + marker.Length <= end && text.Substring(index, marker.Length) == marker) return index;
        }
        return -1;
    }

    private static char Peek(string text, int index, int end)
        => index + 1 < end ? text[index + 1] : '\0';

    private static (string? Label, string? Url, int After) ParseLink(string text, int openBracket, int end)
    {
        var closeBracket = text.IndexOf(']', openBracket + 1);
        if (closeBracket < 0 || closeBracket >= end || closeBracket + 1 >= end || text[closeBracket + 1] != '(')
        {
            return (null, null, 0);
        }
        var closeParen = text.IndexOf(')', closeBracket + 2);
        if (closeParen < 0 || closeParen >= end) return (null, null, 0);
        var label = text[(openBracket + 1)..closeBracket];
        var url = text[(closeBracket + 2)..closeParen].Trim();
        if (label.Length == 0 || url.Length == 0 || url.Contains(' ')) return (null, null, 0);
        return (label, url, closeParen + 1);
    }
}
