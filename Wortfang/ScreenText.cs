using System.Text;
using System.Windows;

namespace Wortfang;

/// <summary>One recognised word and where it sits on the screenshot (physical pixels).</summary>
public sealed class WordBox
{
    public int Index;
    public string Raw = "";
    public Rect Px;
    public double LineTop, LineBottom;
    public int Para = -1;
    public int Token = -1;
}

/// <summary>A word as the reader means it: punctuation attached, line-break hyphenation undone.</summary>
public sealed class Token
{
    public string Text = "";
    public string Clean = "";
    public List<int> Words = new();
    public bool Clickable => Clean.Any(char.IsLetter);
    public string Key => Clean.ToLowerInvariant();
}

public sealed class Paragraph
{
    public List<Token> Tokens = new();
}

/// <summary>Turns raw OCR lines into paragraphs and sentences, so a clicked word comes with its context.</summary>
public sealed class ScreenText
{
    public List<WordBox> Words { get; } = new();
    public List<Paragraph> Paragraphs { get; } = new();

    private static readonly HashSet<string> Abbreviations = new(StringComparer.OrdinalIgnoreCase)
    {
        "z.B.", "bzw.", "usw.", "Dr.", "Nr.", "ca.", "St.", "evtl.", "ggf.", "d.h.", "u.a.", "Hr.", "Fr.", "Prof.", "inkl.", "max.", "min.", "Lv.", "Stk."
    };

    public static ScreenText Build(List<OcrLineResult> lines)
    {
        lines = MergeRows(lines);
        var st = new ScreenText();
        var lineRects = new List<Rect>();
        foreach (var line in lines)
        {
            var r = line.Words[0].Rect;
            foreach (var w in line.Words) r.Union(w.Rect);
            lineRects.Add(r);
        }

        // Group lines that sit directly under each other into paragraphs.
        var paraLines = new List<List<int>>();
        for (int i = 0; i < lines.Count; i++)
        {
            int best = -1;
            double bestGap = double.MaxValue;
            for (int p = 0; p < paraLines.Count; p++)
            {
                var last = lineRects[paraLines[p][^1]];
                if (!Continues(last, lineRects[i])) continue;
                double gap = Math.Abs(lineRects[i].Top - last.Bottom);
                if (gap < bestGap) { bestGap = gap; best = p; }
            }
            if (best >= 0) paraLines[best].Add(i);
            else paraLines.Add(new List<int> { i });
        }

        foreach (var pl in paraLines)
        {
            var para = new Paragraph();
            int paraIndex = st.Paragraphs.Count;
            foreach (int li in pl)
            {
                bool firstInLine = true;
                foreach (var w in lines[li].Words)
                {
                    var box = new WordBox
                    {
                        Index = st.Words.Count, Raw = w.Text, Px = w.Rect, Para = paraIndex,
                        LineTop = lineRects[li].Top, LineBottom = lineRects[li].Bottom,
                    };
                    st.Words.Add(box);

                    var prev = para.Tokens.Count > 0 ? para.Tokens[^1] : null;
                    bool joinsHyphen = firstInLine && prev != null && prev.Text.Length > 2 && prev.Text.EndsWith('-')
                                       && char.IsLetter(prev.Text[^2]) && w.Text.Length > 0 && char.IsLower(w.Text[0]);
                    if (joinsHyphen)
                    {
                        prev!.Text = prev.Text[..^1] + w.Text;
                        prev.Clean = CleanWord(prev.Text);
                        prev.Words.Add(box.Index);
                        box.Token = para.Tokens.Count - 1;
                    }
                    else
                    {
                        box.Token = para.Tokens.Count;
                        para.Tokens.Add(new Token { Text = w.Text, Clean = CleanWord(w.Text), Words = { box.Index } });
                    }
                    firstInLine = false;
                }
            }
            st.Paragraphs.Add(para);
        }
        return st;
    }

    private static Rect BoundsOf(List<OcrWordResult> words)
    {
        var r = words[0].Rect;
        foreach (var w in words) r.Union(w.Rect);
        return r;
    }

    /// <summary>
    /// Windows splits a row of text in two at a wide gap (an ellipsis, a dash, extra spacing). Pieces that sit
    /// side by side on the same row are one line to the reader, so join them before looking for paragraphs.
    /// </summary>
    private static List<OcrLineResult> MergeRows(List<OcrLineResult> lines)
    {
        var rows = new List<List<OcrWordResult>>();
        var rects = new List<Rect>();
        foreach (var line in lines)
        {
            var r = BoundsOf(line.Words);
            int target = -1;
            for (int i = 0; i < rows.Count && target < 0; i++)
            {
                var o = rects[i];
                double small = Math.Min(o.Height, r.Height), big = Math.Max(o.Height, r.Height);
                double overlap = Math.Min(o.Bottom, r.Bottom) - Math.Max(o.Top, r.Top);
                double gap = Math.Max(r.Left - o.Right, o.Left - r.Right);
                if (small / big > 0.5 && overlap > 0.6 * small && gap < 2.5 * big) target = i;
            }
            if (target < 0)
            {
                rows.Add(new List<OcrWordResult>(line.Words));
                rects.Add(r);
            }
            else
            {
                rows[target].AddRange(line.Words);
                var merged = rects[target];
                merged.Union(r);
                rects[target] = merged;
            }
        }
        // A lone opening quote is how a monospaced "…" tends to be misread; nothing else puts „ on its own.
        // Top to bottom, so a row recovered by a later reading pass lands between its neighbours.
        var order = Enumerable.Range(0, rows.Count).OrderBy(i => rects[i].Top + rects[i].Height / 2).ThenBy(i => rects[i].Left);
        return order.Select(i => rows[i]).Select(words => new OcrLineResult(words
            .OrderBy(w => w.Rect.X)
            .Select(w => w.Text == "„" ? w with { Text = "…" } : w)
            .ToList())).ToList();
    }

    private static bool Continues(Rect above, Rect below)
    {
        double small = Math.Min(above.Height, below.Height), big = Math.Max(above.Height, below.Height);
        if (small / big < 0.5) return false;
        double gap = below.Top - above.Bottom;
        if (gap < -0.3 * big || gap > 0.9 * big) return false;
        double overlap = Math.Min(above.Right, below.Right) - Math.Max(above.Left, below.Left);
        return overlap > 0.3 * Math.Min(above.Width, below.Width);
    }

    /// <summary>Strips quotes, brackets and punctuation from both ends of a word.</summary>
    public static string CleanWord(string s)
    {
        int a = 0, b = s.Length - 1;
        while (a <= b && !char.IsLetterOrDigit(s[a])) a++;
        while (b >= a && !char.IsLetterOrDigit(s[b])) b--;
        return a > b ? "" : s[a..(b + 1)];
    }

    private static bool EndsSentence(List<Token> tokens, int index)
    {
        var s = tokens[index].Text.TrimEnd('"', '“', '”', '„', '»', '«', '\'', '’', ')', ']');
        if (s.Length == 0) return false;
        char last = s[^1];
        if (last is '!' or '?') return true;
        if (last == '…' || s.EndsWith("..", StringComparison.Ordinal))
        {
            // A pause in the middle of a sentence ("eine Art … Witz") carries on in lower case.
            var next = index + 1 < tokens.Count ? tokens[index + 1].Clean : "";
            return next.Length == 0 || !char.IsLower(next[0]);
        }
        if (last != '.') return false;
        if (Abbreviations.Contains(s)) return false;
        var body = s.TrimEnd('.');
        if (body.Length == 0) return true;                 // "..." on its own
        if (body.All(char.IsDigit)) return false;          // "3." (ordinal)
        if (body.Length == 1 && char.IsLetter(body[0])) return false; // initial
        return true;
    }

    /// <summary>The first and last token of the sentence that contains the given token range.</summary>
    public (int a, int b) SentenceRange(int para, int from, int to)
    {
        var tokens = Paragraphs[para].Tokens;
        int a = from, b = to;
        while (a > 0 && !EndsSentence(tokens, a - 1)) a--;
        while (b < tokens.Count - 1 && !EndsSentence(tokens, b)) b++;
        const int reach = 28; // keep HUD walls of text from becoming one giant "sentence"
        a = Math.Max(a, from - reach);
        b = Math.Min(b, to + reach);
        return (a, b);
    }

    public string Join(int para, int a, int b)
    {
        var tokens = Paragraphs[para].Tokens;
        var sb = new StringBuilder();
        for (int i = a; i <= b; i++)
        {
            if (sb.Length > 0) sb.Append(' ');
            sb.Append(tokens[i].Text);
        }
        return sb.ToString();
    }
}
