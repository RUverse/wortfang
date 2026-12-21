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

    /// <summary>The answer came from the downloaded dictionary, not the online translator. Never stored.</summary>
    [System.Text.Json.Serialization.JsonIgnore]
    public bool Offline { get; set; }
}

/// <summary>Every translation service answered "too many requests"; nothing is wrong with the connection.</summary>
public sealed class TranslatorBusyException : Exception
{
    public TranslatorBusyException() : base("The translation services are limiting requests right now.") { }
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

    // Google's free endpoint under two client names. Google limits each one separately, so when one answers
    // "429 Too Many Requests" (which can last hours for an address) the other usually still works.
    private static readonly string[] Routes =
    {
        "https://translate.googleapis.com/translate_a/single?client=gtx",
        "https://clients5.google.com/translate_a/single?client=dict-chrome-ex",
    };
    private static readonly TimeSpan Rest = TimeSpan.FromMinutes(10);
    private static readonly TimeSpan ShortRest = TimeSpan.FromMinutes(1);

    /// <summary>The downloadable dictionary that answers when the online translator cannot.</summary>
    public OfflineDictionary Offline { get; } = new();

    /// <summary>Pretend there is no internet, so the self-tests can exercise the offline dictionary.</summary>
    public static bool ForceOffline { get; set; }
    private readonly DateTime[] _restUntil = new DateTime[Routes.Length];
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

        string query = $"&sl={sl}&tl={tl}&dt=t&dt=bd&dj=1&q={Uri.EscapeDataString(text)}";
        bool limited = false;
        Exception? failure = null;

        // Routes that recently refused go last, so a limited one costs a request only once every few minutes.
        var now = DateTime.UtcNow;
        bool allResting = _restUntil.All(t => t > now);

        // With every route down a moment ago, answer from the downloaded dictionary straight away instead of
        // making each click wait for the network to fail again.
        TranslationResult? local = null;
        bool askedLocal = false;
        if (allResting || ForceOffline)
        {
            askedLocal = true;
            local = await Task.Run(() => Offline.Lookup(text, sl, tl));
            if (local != null) return local;
        }

        foreach (int i in Enumerable.Range(0, Routes.Length).OrderBy(i => _restUntil[i] > now ? 1 : 0).ThenBy(i => i))
        {
            if (ForceOffline) { failure = new HttpRequestException("Offline (test)."); break; }
            try
            {
                using var resp = await _http.GetAsync(Routes[i] + query);
                int status = (int)resp.StatusCode;
                if (status == 429 || status == 403 || status >= 500)
                {
                    limited |= status == 429;
                    _restUntil[i] = DateTime.UtcNow + Rest;
                    failure = new HttpRequestException($"The translator answered {status}.");
                    continue;
                }
                resp.EnsureSuccessStatusCode();
                var result = Parse(await resp.Content.ReadAsStringAsync());
                lock (_gate) _cache[key] = result;
                QueueSave();
                return result;
            }
            catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException or JsonException)
            {
                failure = ex;
                _restUntil[i] = DateTime.UtcNow + ShortRest;
            }
        }

        // No online answer. The downloaded dictionary knows single words and set phrases, with their other
        // meanings, which is more than the last resort below does. Its answers are not remembered either.
        if (!askedLocal) local = await Task.Run(() => Offline.Lookup(text, sl, tl));
        if (local != null) return local;
        if (ForceOffline) throw failure!;

        // Last resort: a different service altogether. It knows no dictionary forms, so its answers are not
        // remembered; the next lookup asks Google again.
        if (await FromMyMemoryAsync(text, sl, tl) is { } plain) return plain;

        if (limited) throw new TranslatorBusyException();
        throw failure ?? new HttpRequestException("No translation service answered.");
    }

    private async Task<TranslationResult?> FromMyMemoryAsync(string text, string sl, string tl)
    {
        if (text.Length > 450) return null; // its limit for one request
        try
        {
            var url = $"https://api.mymemory.translated.net/get?q={Uri.EscapeDataString(text)}&langpair={sl}|{tl}";
            using var resp = await _http.GetAsync(url);
            if (!resp.IsSuccessStatusCode) return null;
            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync());
            var root = doc.RootElement;
            if (root.TryGetProperty("responseStatus", out var status) && status.ToString() != "200") return null;
            string? translated = root.GetProperty("responseData").GetProperty("translatedText").GetString();
            return string.IsNullOrWhiteSpace(translated) ? null : new TranslationResult { Text = translated.Trim() };
        }
        catch
        {
            return null;
        }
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

        // Wiktionary is the better authority on gender, so it is asked first. The downloaded dictionary steps in
        // when Wiktionary cannot be reached, and when it has no page for the word.
        ArticleInfo? Local() => Offline.Article(word, App.Settings.SourceLang, App.Settings.TargetLang);

        string article = "";
        string? via = null;
        try
        {
            if (ForceOffline) throw new HttpRequestException("Offline (test).");
            (article, var baseForm) = await GenderFromWiktionaryAsync(word);
            if (article.Length == 0 && baseForm != null && !string.Equals(baseForm, word, StringComparison.Ordinal))
            {
                (article, _) = await GenderFromWiktionaryAsync(baseForm);
                via = baseForm;
            }
        }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException or JsonException)
        {
            return await Task.Run(Local); // not remembered: Wiktionary gets another chance next time
        }

        if (article.Length == 0 && await Task.Run(Local) is { } local)
        {
            article = local.Article;
            via = local.BaseForm;
        }
        lock (_gate) _cache[key] = new TranslationResult { Text = article, BaseForm = article.Length > 0 ? via : null };
        QueueSave();
        return article.Length > 0 ? new ArticleInfo(article, via) : null;
    }

    // ───────────────────────── Definitions ─────────────────────────

    private static readonly Regex DefNoise = new(@"<style.*?</style>|<!--.*?-->|<span class=""defdate"".*?</span>", RegexOptions.Compiled | RegexOptions.Singleline);
    private static readonly Regex DefTags = new(@"<[^>]+>", RegexOptions.Compiled);
    private static readonly Regex FormOf = new(@"form-of-definition-link.*?title=""([^""#]+)""", RegexOptions.Compiled | RegexOptions.Singleline);

    /// <summary>Definitions are offered for the words of a translation, which only English Wiktionary can explain.</summary>
    public static bool CanDefine => App.Settings.TargetLang == "en";

    /// <summary>
    /// What an English word means, from English Wiktionary. Text is a note such as "plural of elegy", BaseForm the
    /// word the definitions belong to, Dict the definitions by part of speech. Null if the word has no entry.
    /// Throws if Wiktionary cannot be reached.
    /// </summary>
    public async Task<TranslationResult?> DefineAsync(string word)
    {
        word = word.Trim();
        if (word.Length == 0) return null;
        string key = "define|" + word;
        lock (_gate)
            if (_cache.TryGetValue(key, out var hit)) return hit.Dict.Count > 0 ? hit : null;
        if (ForceOffline) throw new HttpRequestException("Offline (test).");

        var (groups, baseForm, note) = await DefinitionsAsync(word);
        if (groups.Count == 0 && word.Any(char.IsUpper)) (groups, baseForm, note) = await DefinitionsAsync(word.ToLowerInvariant());

        var result = new TranslationResult { BaseForm = word.Any(char.IsUpper) && groups.Count > 0 ? word.ToLowerInvariant() : word };
        if (baseForm != null && groups.Count == 0)
        {
            // "elegies" is only "plural of elegy": show that, with what an elegy is.
            var (ofBase, _, _) = await DefinitionsAsync(baseForm);
            if (ofBase.Count > 0)
            {
                result.Text = note;
                result.BaseForm = baseForm;
                groups = ofBase;
            }
        }
        result.Dict = groups;
        lock (_gate) _cache[key] = result;
        QueueSave();
        return groups.Count > 0 ? result : null;
    }

    private async Task<(List<DictGroup> groups, string? baseForm, string note)> DefinitionsAsync(string word)
    {
        var groups = new List<DictGroup>();
        string? baseForm = null;
        string note = "";
        string url = "https://en.wiktionary.org/api/rest_v1/page/definition/" + Uri.EscapeDataString(word.Replace(' ', '_'));
        using var resp = await _wiki.GetAsync(url);
        if (resp.StatusCode == System.Net.HttpStatusCode.NotFound) return (groups, null, note);
        resp.EnsureSuccessStatusCode();
        using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync());
        if (!doc.RootElement.TryGetProperty("en", out var english)) return (groups, null, note);

        foreach (var entry in english.EnumerateArray())
        {
            string pos = entry.TryGetProperty("partOfSpeech", out var p) ? (p.GetString() ?? "").ToLowerInvariant() : "";
            var group = groups.FirstOrDefault(g => g.Pos == pos);
            if (!entry.TryGetProperty("definitions", out var definitions)) continue;
            foreach (var definition in definitions.EnumerateArray())
            {
                string html = definition.TryGetProperty("definition", out var d) ? d.GetString() ?? "" : "";
                string text = System.Net.WebUtility.HtmlDecode(DefTags.Replace(DefNoise.Replace(html, ""), ""));
                text = Regex.Replace(text, @"\s+", " ").Trim();
                if (text.Length == 0) continue;
                if (FormOf.Match(html) is { Success: true } form)
                {
                    if (baseForm == null)
                    {
                        baseForm = System.Net.WebUtility.HtmlDecode(form.Groups[1].Value);
                        note = text.TrimEnd('.');
                    }
                    continue; // "plural of elegy" is a pointer, not a definition
                }
                if (group == null) groups.Add(group = new DictGroup { Pos = pos });
                if (group.Terms.Count < 3) group.Terms.Add(text);
            }
        }
        return (groups.Take(3).ToList(), baseForm, note);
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
