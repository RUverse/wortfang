using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Wortfang;

public sealed class DictGroup
{
    public string Pos { get; set; } = "";
    public List<string> Terms { get; set; } = new();
}

public sealed class TranslationResult
{
    public string Text { get; set; } = "";
    public string? BaseForm { get; set; }
    public List<DictGroup> Dict { get; set; } = new();
}

/// <summary>A noun's article. BaseForm is set when the article belongs to the dictionary form rather than the word asked about.</summary>
public sealed record ArticleInfo(string Article, string? BaseForm);

/// <summary>
/// Looks words and sentences up with Google Translate's free web endpoint and remembers every
/// answer on disk, so a word you have met before appears instantly (and works offline).
/// </summary>
public sealed class Translator
{
    private readonly HttpClient _http = new() { Timeout = TimeSpan.FromSeconds(8) };
    private readonly HttpClient _wiki = new() { Timeout = TimeSpan.FromSeconds(8) };
    private readonly Dictionary<string, TranslationResult> _cache;
    private readonly object _gate = new();
    private int _saveQueued;

    private static string CachePath => Path.Combine(App.DataDir, "translation-cache.json");

    public Translator()
    {
        _http.DefaultRequestHeaders.UserAgent.ParseAdd("Mozilla/5.0");
        _wiki.DefaultRequestHeaders.UserAgent.ParseAdd("Wortfang/1.0 (language-learning overlay)");
        _cache = Json.Read<Dictionary<string, TranslationResult>>(CachePath) ?? new();
    }

    /// <summary>True for a word shouted in capitals, as on buttons and headings ("ANSTRENGEN").</summary>
    public static bool IsAllCaps(string word) => word.Length > 1 && word.Any(char.IsLetter) && !word.Any(char.IsLower);

    public static string TitleCase(string word) => char.ToUpperInvariant(word[0]) + word[1..].ToLowerInvariant();

    public async Task<TranslationResult> TranslateWordAsync(string word)
    {
        if (IsAllCaps(word))
        {
            // Capitals translate badly as written ("VERSCHRÄNKUNG" → "ENTRANCEMENT"). When they bring back no
            // dictionary entry, ask again spelled like an ordinary word.
            var caps = await TranslateAsync(word);
            if (caps.Dict.Count == 0) return await TranslateWordAsync(TitleCase(word));
            return new TranslationResult
            {
                Text = IsAllCaps(caps.Text) ? caps.Text.ToLowerInvariant() : caps.Text,
                BaseForm = caps.BaseForm,
                Dict = caps.Dict,
            };
        }

        var r = await TranslateAsync(word);
        // A capitalised sentence opener ("Gehen wir!") sometimes comes back untranslated; retry in lower case.
        if (r.Dict.Count == 0 && word.Length > 1 && char.IsUpper(word[0]) && string.Equals(r.Text, word, StringComparison.OrdinalIgnoreCase))
        {
            var lower = await TranslateAsync(word.ToLowerInvariant());
            if (!string.Equals(lower.Text, word, StringComparison.OrdinalIgnoreCase)) return lower;
        }
        return r;
    }

    public async Task<TranslationResult> TranslateAsync(string text)
    {
        string sl = App.Settings.SourceLang, tl = App.Settings.TargetLang;
        string key = $"{sl}>{tl}|{text}";
        lock (_gate)
            if (_cache.TryGetValue(key, out var hit)) return hit;

        var url = $"https://translate.googleapis.com/translate_a/single?client=gtx&sl={sl}&tl={tl}&dt=t&dt=bd&dj=1&q={Uri.EscapeDataString(text)}";
        using var resp = await _http.GetAsync(url);
        resp.EnsureSuccessStatusCode();
        var result = Parse(await resp.Content.ReadAsStringAsync());

        lock (_gate) _cache[key] = result;
        QueueSave();
        return result;
    }

    /// <summary>
    /// der/die/das for a German noun, from German Wiktionary. Returns null when the word is not a noun
    /// (or not German). Inflected forms such as "Straßen" resolve to their base form ("die Straße").
    /// </summary>
    public async Task<ArticleInfo?> ArticleAsync(string word)
    {
        if (App.Settings.SourceLang != "de" || word.Length < 2 || !char.IsUpper(word[0])) return null;
        if (!word.All(c => char.IsLetter(c) || c == '-')) return null;

        string key = "article|" + word;
        lock (_gate)
            if (_cache.TryGetValue(key, out var hit))
                return hit.Text.Length > 0 ? new ArticleInfo(hit.Text, hit.BaseForm) : null;

        var (article, baseForm) = await GenderFromWiktionaryAsync(word);
        string? via = null;
        if (article.Length == 0 && baseForm != null && !string.Equals(baseForm, word, StringComparison.Ordinal))
        {
            (article, _) = await GenderFromWiktionaryAsync(baseForm);
            via = baseForm;
        }

        lock (_gate) _cache[key] = new TranslationResult { Text = article, BaseForm = article.Length > 0 ? via : null };
        QueueSave();
        return article.Length > 0 ? new ArticleInfo(article, via) : null;
    }

    private async Task<(string article, string? baseForm)> GenderFromWiktionaryAsync(string title)
    {
        var url = "https://de.wiktionary.org/w/api.php?action=query&prop=revisions&rvprop=content&rvslots=main&format=json&formatversion=2&redirects=1&titles="
                  + Uri.EscapeDataString(title);
        using var resp = await _wiki.GetAsync(url);
        resp.EnsureSuccessStatusCode();
        using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync());

        if (!doc.RootElement.TryGetProperty("query", out var query) || !query.TryGetProperty("pages", out var pages) || pages.GetArrayLength() == 0)
            return ("", null);
        var page = pages[0];
        if (!page.TryGetProperty("revisions", out var revisions) || revisions.GetArrayLength() == 0) return ("", null);
        string text = revisions[0].GetProperty("slots").GetProperty("main").GetProperty("content").GetString() ?? "";

        // Only the German entry counts; the page may also describe the same spelling in other languages.
        int start = text.IndexOf("{{Sprache|Deutsch}}", StringComparison.Ordinal);
        if (start < 0) return ("", null);
        var next = Regex.Match(text[(start + 5)..], @"\n== [^=]");
        string german = next.Success ? text.Substring(start, next.Index + 5) : text[start..];

        var articles = new List<string>();
        foreach (Match m in Regex.Matches(german, @"\|\s*Genus(?: \d)?\s*=\s*([mfn0])"))
        {
            string a = m.Groups[1].Value switch { "m" => "der", "f" => "die", "n" => "das", _ => "die" }; // 0 = plural only
            if (!articles.Contains(a)) articles.Add(a);
        }
        var grund = Regex.Match(german, @"\{\{Grundformverweis Dekl\|([^}|]+)");
        return (string.Join("/", articles), grund.Success ? grund.Groups[1].Value.Trim() : null);
    }

    private static TranslationResult Parse(string json)
    {
        var result = new TranslationResult();
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;

        if (root.TryGetProperty("sentences", out var sentences) && sentences.ValueKind == JsonValueKind.Array)
        {
            var sb = new StringBuilder();
            foreach (var s in sentences.EnumerateArray())
                if (s.TryGetProperty("trans", out var t) && t.ValueKind == JsonValueKind.String) sb.Append(t.GetString());
            result.Text = sb.ToString().Trim();
        }

        if (root.TryGetProperty("dict", out var dict) && dict.ValueKind == JsonValueKind.Array)
        {
            foreach (var d in dict.EnumerateArray())
            {
                var group = new DictGroup();
                if (d.TryGetProperty("pos", out var pos) && pos.ValueKind == JsonValueKind.String) group.Pos = pos.GetString() ?? "";
                if (d.TryGetProperty("terms", out var terms) && terms.ValueKind == JsonValueKind.Array)
                    foreach (var term in terms.EnumerateArray().Take(6))
                        if (term.ValueKind == JsonValueKind.String) group.Terms.Add(term.GetString() ?? "");
                if (result.BaseForm == null && d.TryGetProperty("base_form", out var bf) && bf.ValueKind == JsonValueKind.String)
                    result.BaseForm = bf.GetString();
                if (group.Terms.Count > 0) result.Dict.Add(group);
            }
        }
        return result;
    }

    private void QueueSave()
    {
        if (Interlocked.Exchange(ref _saveQueued, 1) == 1) return;
        Task.Run(async () =>
        {
            await Task.Delay(1500);
            Interlocked.Exchange(ref _saveQueued, 0);
            try
            {
                Dictionary<string, TranslationResult> copy;
                lock (_gate) copy = new(_cache);
                Json.Write(CachePath, copy);
            }
            catch
            {
                // The cache is a convenience; losing a write is harmless.
            }
        });
    }

    public void Flush()
    {
        try
        {
            lock (_gate) Json.Write(CachePath, new Dictionary<string, TranslationResult>(_cache));
        }
        catch
        {
        }
    }
}
