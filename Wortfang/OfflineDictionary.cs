using System.Formats.Tar;
using System.IO.Compression;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using SharpCompress.Compressors.Xz;

namespace Wortfang;

/// <summary>What is known about a dictionary that has been downloaded.</summary>
public sealed class DictionaryInfo
{
    public string Pair { get; set; } = "";      // "deu-eng"
    public string Edition { get; set; } = "";
    public int Headwords { get; set; }
    public DateTime Installed { get; set; }
}

/// <summary>
/// A downloadable dictionary from FreeDict (freedict.org), kept on disk and looked up locally. It answers single
/// words and set phrases when the online translator cannot: no internet, or the translator refusing requests.
/// The data stays compressed on disk and is never loaded whole: a lookup reads a few kilobytes.
/// </summary>
public sealed class OfflineDictionary
{
    private const string DatabaseUrl = "https://freedict.org/freedict-database.json";
    private const int SparseStep = 64; // one index line in 64 is kept in memory as a signpost

    // FreeDict names its dictionaries with three-letter codes.
    private static readonly Dictionary<string, string> Iso3 = new()
    {
        ["de"] = "deu", ["en"] = "eng", ["fr"] = "fra", ["es"] = "spa", ["it"] = "ita", ["pt"] = "por", ["nl"] = "nld",
        ["pl"] = "pol", ["ru"] = "rus", ["tr"] = "tur", ["fa"] = "fas", ["ar"] = "ara", ["uk"] = "ukr", ["hi"] = "hin",
        ["zh-CN"] = "zho", ["ja"] = "jpn", ["ko"] = "kor",
    };

    private readonly object _gate = new();
    private readonly Dictionary<string, Loaded?> _loaded = new();
    private readonly HttpClient _http = new() { Timeout = TimeSpan.FromMinutes(10) };

    public OfflineDictionary()
    {
        _http.DefaultRequestHeaders.UserAgent.ParseAdd("Wortfang/1.0 (language-learning overlay)");
    }

    private static string Root => Path.Combine(App.DataDir, "dictionaries");

    /// <summary>FreeDict's name for a language pair, or null if it has no code for one of the two.</summary>
    public static string? PairFor(string source, string target) =>
        Iso3.TryGetValue(source, out var a) && Iso3.TryGetValue(target, out var b) ? $"{a}-{b}" : null;

    public DictionaryInfo? Installed(string source, string target) => Load(source, target)?.Info;

    // ───────────────────────── Looking words up ─────────────────────────

    /// <summary>The dictionary's answer for a word or set phrase, or null if it is not installed or does not know it.</summary>
    public TranslationResult? Lookup(string text, string source, string target)
    {
        var dict = Load(source, target);
        if (dict == null) return null;
        try
        {
            lock (_gate)
            {
                string asked = text.Trim();
                bool single = !asked.Any(char.IsWhiteSpace);
                var entries = Gather(dict, asked, source, single);
                string? baseForm = null;

                if (entries.Count == 0 && single)
                {
                    // Not listed as written: try the dictionary forms it could be an inflection of.
                    foreach (var candidate in WordForms.Candidates(Norm(asked), source))
                    {
                        string form = char.IsUpper(asked[0]) && !Translator.IsAllCaps(asked) ? Translator.TitleCase(candidate) : candidate;
                        var found = Gather(dict, form, source, true);
                        // "wartet" must not land on the noun "Waren": a word written small is no capitalised noun.
                        if (char.IsLower(form[0]) && !found.Any(e => e.Pattern || (e.Headword.Length > 0 && char.IsLower(e.Headword[0])))) continue;
                        if (found.Count == 0) continue;
                        entries = found;
                        asked = form;
                        baseForm = found.Any(e => e.Headword == form || e.Pattern) ? form
                            : found.FirstOrDefault(e => string.Equals(e.Headword, form, StringComparison.OrdinalIgnoreCase))?.Headword ?? form;
                        break;
                    }
                }
                if (entries.Count == 0) return null;

                bool plural = ReadsAsPlural(entries, asked);
                var ranked = Rank(entries, asked, plural);
                var top = ranked.FirstOrDefault(e => e.Terms.Count > 0);
                if (top == null) return null;
                if (baseForm == null && plural) baseForm = PluralBase(ranked, asked);
                if (baseForm == null && single) baseForm = VerbBase(top, asked);

                var result = new TranslationResult
                {
                    Text = string.Join(", ", top.Terms.Take(3)),
                    BaseForm = baseForm,
                    Offline = true,
                };
                foreach (var group in ranked.Where(e => e.Terms.Count > 0).GroupBy(e => e.Pos).Take(3))
                {
                    var terms = group.SelectMany(e => e.Terms).Distinct(StringComparer.OrdinalIgnoreCase).Take(6).ToList();
                    result.Dict.Add(new DictGroup { Pos = group.Key, Terms = terms });
                }
                return result;
            }
        }
        catch (Exception ex) when (ex is IOException or InvalidDataException or FormatException)
        {
            return null; // a damaged download must not break the card; the online route still works
        }
    }

    /// <summary>der/die/das for a German noun. For a plural ("Straßen") the article of its singular, named in BaseForm.</summary>
    public ArticleInfo? Article(string word, string source, string target)
    {
        if (source != "de") return null;
        var dict = Load(source, target);
        if (dict == null) return null;
        try
        {
            lock (_gate)
            {
                var exact = Read(dict, Norm(word)).Where(e => e.Headword == word).ToList();
                if (ReadsAsPlural(exact, word) && PluralBase(exact, word) is { } singularForm)
                {
                    string viaBase = Genders(Read(dict, Norm(singularForm)).Where(e => e.Headword == singularForm).ToList());
                    if (viaBase.Length > 0) return new ArticleInfo(viaBase, singularForm);
                }
                string own = Genders(exact);
                return own.Length > 0 ? new ArticleInfo(own, null) : null;
            }
        }
        catch (Exception ex) when (ex is IOException or InvalidDataException or FormatException)
        {
            return null;
        }
    }

    /// <summary>
    /// The gender most entries agree on. A second one is added only when several entries carry it ("der/das Gefallen"):
    /// a single stray entry is more often a slip in the data than a real second gender.
    /// </summary>
    private static string Genders(List<Entry> entries)
    {
        var groups = entries.Where(e => e.Gender.Length > 0 && !e.Plural)
            .GroupBy(e => e.Gender)
            .OrderByDescending(g => g.Count()).ThenByDescending(g => g.Max(e => e.Examples))
            .ToList();
        if (groups.Count == 0) return "";
        int total = groups.Sum(g => g.Count());
        var chosen = groups.Take(1).Concat(groups.Skip(1).Take(1).Where(g => g.Count() >= 2 && g.Count() * 5 >= total * 2));
        return string.Join("/", chosen.Select(g => g.Key));
    }

    // German verbs are mostly filed with what they take: "jdn./etw. nennen", "jdm. etw. schulden", "sich anstrengen".
    private static readonly string[] VerbPatterns = { "etw", "jdn", "jdm", "sich", "jdnetw", "jdn etw", "jdm etw", "sich etw" };

    /// <summary>Everything filed under a word, including, for a German verb, the entries that name its objects.</summary>
    private List<Entry> Gather(Loaded dict, string asked, string source, bool single)
    {
        var entries = Read(dict, Norm(asked));
        if (entries.Count == 0 && asked.Contains('-')) entries = Read(dict, Norm(asked.Replace('-', ' ')));
        if (!single || source != "de") return entries;

        // A capitalised word inside a sentence is a noun; anything else may be a verb.
        bool nounLike = char.IsUpper(asked[0]) && !Translator.IsAllCaps(asked) && entries.Any(e => e.Headword == asked);
        if (nounLike) return entries;
        string key = Norm(asked);
        foreach (var pattern in VerbPatterns)
            foreach (var entry in Read(dict, pattern + " " + key))
            {
                entry.Pattern = true;
                entries.Add(entry);
            }
        return entries;
    }

    /// <summary>"Wachen" is both the plural of "Wache" and a noun of its own; go with what most entries say.</summary>
    private static bool ReadsAsPlural(List<Entry> entries, string asked)
    {
        var exact = entries.Where(e => e.Headword == asked).ToList();
        if (exact.Count == 0) exact = entries.Where(e => string.Equals(e.Headword, asked, StringComparison.OrdinalIgnoreCase)).ToList();
        int plural = exact.Count(e => e.Plural), singular = exact.Count(e => !e.Plural && e.Terms.Count > 0);
        return plural > 0 && plural >= singular;
    }

    /// <summary>Best entry first: the word as asked, the fitting number, a general sense before a specialist one, well-documented senses first.</summary>
    private static List<Entry> Rank(List<Entry> entries, string asked, bool plural)
    {
        int Tier(Entry e) => e.Headword == asked || e.Pattern ? 0 : string.Equals(e.Headword, asked, StringComparison.OrdinalIgnoreCase) ? 1 : 2;
        return entries
            .OrderBy(Tier)
            .ThenBy(e => e.Plural != plural)
            .ThenBy(e => e.Labelled)
            .ThenBy(e => e.Pos.Length == 0)      // bare verb forms and stray phrases carry no grammar
            .ThenByDescending(e => e.Examples)
            .ThenBy(e => e.Intransitive && !e.Pattern ? 0 : e.Pattern ? 1 : 2) // "liegen" itself, then "jdn. nennen", then odd senses
            .ThenBy(e => e.Order)
            .ToList();
    }

    /// <summary>For a plural headword, the singular among its cross-references: the one it is all but a prefix of.</summary>
    private static string? PluralBase(List<Entry> entries, string asked)
    {
        string word = Fold(asked.Trim());
        string? best = null;
        int bestScore = 0;
        foreach (var entry in entries.Where(e => e.Plural))
            foreach (var reference in entry.References.Where(r => !r.Contains(' ')))
            {
                string folded = Fold(reference);
                int same = 0;
                while (same < folded.Length && same < word.Length && folded[same] == word[same]) same++;
                if (same >= 3 && same >= folded.Length - 2 && same > bestScore && !string.Equals(reference, asked, StringComparison.OrdinalIgnoreCase))
                {
                    best = reference;
                    bestScore = same;
                }
            }
        return best;
    }

    /// <summary>A verb form such as "ging" is listed bare, with its infinitive first among the cross-references ("gehen").</summary>
    private static string? VerbBase(Entry top, string asked)
    {
        if (top.Pos.Length > 0 || top.Plural || top.Gender.Length > 0 || top.Pattern) return null;
        string word = Fold(asked);
        foreach (var reference in top.References.Where(r => !r.Contains(' ')).Take(2))
        {
            string folded = Fold(reference);
            if (!folded.EndsWith('n') || folded == word) continue;
            string stem = word.StartsWith("ge", StringComparison.Ordinal) && word.Length > 5 && !folded.StartsWith("ge", StringComparison.Ordinal) ? word[2..] : word;
            if (folded[0] == stem[0]) return reference;
        }
        return null;
    }

    private static string Fold(string s) =>
        s.ToLowerInvariant().Replace("ä", "a").Replace("ö", "o").Replace("ü", "u").Replace("ß", "ss");

    /// <summary>The form words take in the index: lower case, letters and digits only, single spaces.</summary>
    internal static string Norm(string s)
    {
        var sb = new StringBuilder(s.Length);
        bool gap = false;
        foreach (char c in s.Trim().ToLowerInvariant())
        {
            if (char.IsLetterOrDigit(c))
            {
                if (gap && sb.Length > 0) sb.Append(' ');
                gap = false;
                sb.Append(c);
            }
            else if (char.IsWhiteSpace(c)) gap = true;
        }
        return sb.ToString();
    }

    // ───────────────────────── Reading the files ─────────────────────────

    private sealed class Loaded
    {
        public required string Dir;
        public required DictionaryInfo Info;
        public required byte[][] SignKeys;   // every SparseStep-th index key
        public required long[] SignPos;      // and where its line starts in the index file
        public required int ChunkLength;     // dictzip: uncompressed size of each chunk
        public required long[] ChunkStart;   // dictzip: where each compressed chunk starts, plus the end

        public string IndexPath => Path.Combine(Dir, "index.tsv");
        public string DataPath => Path.Combine(Dir, "dict.dz");
    }

    private sealed class Entry
    {
        public string Headword = "";
        public string Pos = "";
        public string Gender = "";   // der, die, das
        public bool Plural;
        public bool Labelled;        // a specialist or dated sense, marked like "[adm.]" or "[obs.]"
        public bool Pattern;         // filed with its objects: "jdn./etw. nennen"
        public bool Intransitive;
        public int Examples;
        public long Order;
        public List<string> Terms = new();
        public List<string> References = new();
    }

    private Loaded? Load(string source, string target)
    {
        string? pair = PairFor(source, target);
        if (pair == null) return null;
        lock (_gate)
        {
            if (_loaded.TryGetValue(pair, out var known)) return known;
            Loaded? loaded = null;
            try
            {
                string dir = Path.Combine(Root, pair);
                var info = Json.Read<DictionaryInfo>(Path.Combine(dir, "info.json"));
                if (info != null && File.Exists(Path.Combine(dir, "index.tsv")) && File.Exists(Path.Combine(dir, "dict.dz")))
                {
                    var (keys, positions) = ReadSignposts(Path.Combine(dir, "index.tsv"));
                    var (chunkLength, chunkStart) = ReadDictzipHeader(Path.Combine(dir, "dict.dz"));
                    loaded = new Loaded { Dir = dir, Info = info, SignKeys = keys, SignPos = positions, ChunkLength = chunkLength, ChunkStart = chunkStart };
                }
            }
            catch (Exception ex) when (ex is IOException or InvalidDataException or JsonException or UnauthorizedAccessException)
            {
                loaded = null;
            }
            _loaded[pair] = loaded;
            return loaded;
        }
    }

    private static (byte[][] keys, long[] positions) ReadSignposts(string indexPath)
    {
        var bytes = File.ReadAllBytes(indexPath);
        var keys = new List<byte[]>();
        var positions = new List<long>();
        int line = 0, start = 0;
        while (start < bytes.Length)
        {
            int end = Array.IndexOf(bytes, (byte)'\n', start);
            if (end < 0) end = bytes.Length;
            if (line % SparseStep == 0)
            {
                int tab = Array.IndexOf(bytes, (byte)'\t', start, end - start);
                if (tab > start)
                {
                    keys.Add(bytes[start..tab]);
                    positions.Add(start);
                }
            }
            line++;
            start = end + 1;
        }
        return (keys.ToArray(), positions.ToArray());
    }

    /// <summary>All entries filed under one index key.</summary>
    private static List<Entry> Read(Loaded dict, string key)
    {
        var entries = new List<Entry>();
        if (key.Length == 0) return entries;
        var target = Encoding.UTF8.GetBytes(key);

        // The last signpost that sorts before the key: its stretch of the index is where the key's lines begin.
        int lo = 0, hi = dict.SignKeys.Length - 1, sign = -1;
        while (lo <= hi)
        {
            int mid = (lo + hi) / 2;
            if (dict.SignKeys[mid].AsSpan().SequenceCompareTo(target) < 0) { sign = mid; lo = mid + 1; }
            else hi = mid - 1;
        }

        using var index = new FileStream(dict.IndexPath, FileMode.Open, FileAccess.Read, FileShare.Read);
        index.Position = sign < 0 ? 0 : dict.SignPos[sign];
        using var reader = new StreamReader(index, new UTF8Encoding(false), false, 8192);
        while (reader.ReadLine() is { } line)
        {
            var parts = line.Split('\t');
            if (parts.Length != 3) continue;
            int order = Encoding.UTF8.GetBytes(parts[0]).AsSpan().SequenceCompareTo(target);
            if (order < 0) continue;
            if (order > 0) break;
            long offset = long.Parse(parts[1]);
            int length = int.Parse(parts[2]);
            if (length is <= 0 or > 200_000) continue;
            var entry = Parse(Encoding.UTF8.GetString(ReadData(dict, offset, length)));
            entry.Order = offset;
            entries.Add(entry);
            if (entries.Count >= 40) break;
        }
        return entries;
    }

    /// <summary>
    /// dictzip is a gzip file cut into chunks that can each be unpacked alone, with a table of chunk sizes in the
    /// header. That is what lets one entry be read without unpacking the other hundred megabytes.
    /// </summary>
    private static (int chunkLength, long[] chunkStart) ReadDictzipHeader(string path)
    {
        using var fs = File.OpenRead(path);
        using var br = new BinaryReader(fs);
        if (br.ReadByte() != 0x1F || br.ReadByte() != 0x8B) throw new InvalidDataException("Not a gzip file.");
        br.ReadByte();
        int flags = br.ReadByte();
        br.ReadBytes(6);
        if ((flags & 4) == 0) throw new InvalidDataException("Not a dictzip file.");

        int extraLength = br.ReadUInt16();
        long extraEnd = fs.Position + extraLength;
        int chunkLength = 0;
        int[]? sizes = null;
        while (fs.Position + 4 <= extraEnd)
        {
            byte id1 = br.ReadByte(), id2 = br.ReadByte();
            int length = br.ReadUInt16();
            long next = fs.Position + length;
            if (id1 == 'R' && id2 == 'A')
            {
                br.ReadUInt16(); // version
                chunkLength = br.ReadUInt16();
                int count = br.ReadUInt16();
                sizes = new int[count];
                for (int i = 0; i < count; i++) sizes[i] = br.ReadUInt16();
            }
            fs.Position = next;
        }
        if (sizes == null || chunkLength == 0) throw new InvalidDataException("Not a dictzip file.");

        fs.Position = extraEnd;
        if ((flags & 8) != 0) while (br.ReadByte() != 0) { }   // original file name
        if ((flags & 16) != 0) while (br.ReadByte() != 0) { }  // comment
        if ((flags & 2) != 0) br.ReadBytes(2);                 // header checksum

        var starts = new long[sizes.Length + 1];
        starts[0] = fs.Position;
        for (int i = 0; i < sizes.Length; i++) starts[i + 1] = starts[i] + sizes[i];
        return (chunkLength, starts);
    }

    private static byte[] ReadData(Loaded dict, long offset, int length)
    {
        var result = new byte[length];
        int written = 0;
        int first = (int)(offset / dict.ChunkLength), last = (int)((offset + length - 1) / dict.ChunkLength);
        if (last >= dict.ChunkStart.Length - 1) throw new InvalidDataException("The dictionary index points past its data.");

        using var fs = new FileStream(dict.DataPath, FileMode.Open, FileAccess.Read, FileShare.Read);
        var plain = new byte[dict.ChunkLength];
        for (int chunk = first; chunk <= last; chunk++)
        {
            var packed = new byte[dict.ChunkStart[chunk + 1] - dict.ChunkStart[chunk]];
            fs.Position = dict.ChunkStart[chunk];
            fs.ReadExactly(packed);

            int from = chunk == first ? (int)(offset % dict.ChunkLength) : 0;
            int to = chunk == last ? (int)((offset + length - 1) % dict.ChunkLength) + 1 : dict.ChunkLength;
            using var inflate = new DeflateStream(new MemoryStream(packed), CompressionMode.Decompress);
            int got = inflate.ReadAtLeast(plain.AsSpan(0, to), to, throwOnEndOfStream: false);
            if (got < to) throw new InvalidDataException("A dictionary chunk is shorter than its index says.");
            Array.Copy(plain, from, result, written, to - from);
            written += to - from;
        }
        return result;
    }

    // ───────────────────────── Understanding an entry ─────────────────────────

    private static readonly Regex HeadLine = new(@"^(?<word>.+?)(?:\s+/[^/]*/)?(?:\s+<(?<tags>[^>]*)>)?\s*$", RegexOptions.Compiled);
    private static readonly Regex Numbered = new(@"^\d+\.\s+(?<text>.*?)(?:\s*\d+\.)?$", RegexOptions.Compiled);
    private static readonly Regex Dated = new(@"\[(obs|archaic|dated|rare|poet|slang|vulg|coll)\.?\]", RegexOptions.Compiled);
    private static readonly Regex Braces = new(@"\{([^}]*)\}", RegexOptions.Compiled);
    private static readonly Regex Markup = new(@"<[^>]*>|(?<=^|\s)/[^/\s][^/]*/(?=$|[\s,])", RegexOptions.Compiled);

    /// <summary>
    /// Entries are plain text. The first line is the word, its pronunciation and grammar ("Berghang /…/ &lt;masc, n, sg&gt;");
    /// then come the translations, quoted examples, synonyms and cross-references.
    /// </summary>
    private static Entry Parse(string text)
    {
        var entry = new Entry();
        var lines = text.Replace("\r", "").Split('\n');
        if (lines.Length == 0) return entry;

        var head = HeadLine.Match(lines[0].Trim());
        entry.Headword = head.Success ? head.Groups["word"].Value.Trim() : lines[0].Trim();
        foreach (var tag in head.Groups["tags"].Value.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            switch (tag)
            {
                case "masc": entry.Gender = "der"; break;
                case "fem": entry.Gender = "die"; break;
                case "neut": entry.Gender = "das"; break;
                case "pl": entry.Plural = true; break;
                case "sg": break;
                case "intr": entry.Intransitive = true; break;
                case "n": entry.Pos = "noun"; break;
                case "v" or "vt" or "vi" or "vr": entry.Pos = "verb"; break;
                case "adj": entry.Pos = "adjective"; break;
                case "adv": entry.Pos = "adverb"; break;
                case "prep": entry.Pos = "preposition"; break;
                case "conj": entry.Pos = "conjunction"; break;
                case "pron": entry.Pos = "pronoun"; break;
                case "num": entry.Pos = "numeral"; break;
                case "interj" or "int": entry.Pos = "interjection"; break;
            }
        }
        if (entry.Pos.Length == 0 && (entry.Plural || entry.Gender.Length > 0)) entry.Pos = "noun";

        var body = lines.Skip(1).Select(l => l.Trim()).Where(l => l.Length > 0).ToList();
        bool numbered = body.Any(l => Numbered.IsMatch(l)); // dictionaries built from Wiktionary number their senses
        foreach (var line in body)
        {
            if (line.StartsWith('"')) { entry.Examples++; continue; }
            if (line.StartsWith("see:", StringComparison.OrdinalIgnoreCase))
            {
                entry.References.AddRange(Braces.Matches(line).Select(m => m.Groups[1].Value.Trim()));
                continue;
            }
            if (line.StartsWith("Synonym", StringComparison.OrdinalIgnoreCase) || line.StartsWith("Note:", StringComparison.OrdinalIgnoreCase)
                || line.StartsWith("Antonym", StringComparison.OrdinalIgnoreCase)) continue;

            string content = line;
            if (numbered)
            {
                var m = Numbered.Match(line);
                if (!m.Success) continue; // a definition in the source language, not a translation
                content = m.Groups["text"].Value;
            }
            if (entry.Terms.Count == 0 && (content.StartsWith('[') || Dated.IsMatch(content))) entry.Labelled = true;

            content = Regex.Replace(Markup.Replace(content, " "), @"\s+", " ").Replace(" ,", ",").Trim();
            foreach (var term in content.Split(", ", StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                if (term.Any(char.IsLetter) && !entry.Terms.Contains(term)) entry.Terms.Add(term.TrimEnd(','));
        }
        return entry;
    }

    // ───────────────────────── Downloading and installing ─────────────────────────

    /// <summary>Downloads the dictionary for a language pair from FreeDict and installs it. Throws if there is none.</summary>
    public async Task InstallAsync(string source, string target, IProgress<string> progress, CancellationToken cancel)
    {
        string pair = PairFor(source, target) ?? throw new InvalidOperationException("FreeDict has no dictionary for this language pair.");
        progress.Report("Looking the dictionary up at FreeDict…");

        string? url = null, checksum = null, edition = "";
        long size = 0;
        int headwords = 0;
        using (var doc = JsonDocument.Parse(await _http.GetStringAsync(DatabaseUrl, cancel)))
        {
            foreach (var item in doc.RootElement.EnumerateArray())
            {
                if (!item.TryGetProperty("name", out var name) || name.GetString() != pair) continue;
                if (item.TryGetProperty("edition", out var ed)) edition = ed.GetString() ?? "";
                if (item.TryGetProperty("headwords", out var hw)) int.TryParse(hw.ToString(), out headwords);
                foreach (var release in item.GetProperty("releases").EnumerateArray())
                {
                    if (release.GetProperty("platform").GetString() != "dictd") continue;
                    url = release.GetProperty("URL").GetString();
                    if (release.TryGetProperty("checksum", out var sum)) checksum = sum.GetString();
                    if (release.TryGetProperty("size", out var sz)) long.TryParse(sz.ToString(), out size);
                }
            }
        }
        if (url == null || !url.StartsWith("https://download.freedict.org/", StringComparison.Ordinal))
            throw new InvalidOperationException("FreeDict has no dictionary for this language pair.");

        Directory.CreateDirectory(Root);
        string archive = Path.Combine(Root, pair + ".download");
        try
        {
            using (var response = await _http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, cancel))
            {
                response.EnsureSuccessStatusCode();
                long total = response.Content.Headers.ContentLength ?? size;
                await using var from = await response.Content.ReadAsStreamAsync(cancel);
                await using var to = File.Create(archive);
                var buffer = new byte[81920];
                long done = 0;
                int read, lastPercent = -1;
                while ((read = await from.ReadAsync(buffer, cancel)) > 0)
                {
                    await to.WriteAsync(buffer.AsMemory(0, read), cancel);
                    done += read;
                    int percent = total > 0 ? (int)(done * 100 / total) : 0;
                    if (percent != lastPercent)
                    {
                        lastPercent = percent;
                        progress.Report(total > 0 ? $"Downloading {total / 1048576.0:0.#} MB… {percent}%" : $"Downloading… {done / 1048576.0:0.#} MB");
                    }
                }
            }

            if (checksum is { Length: 128 })
            {
                progress.Report("Checking the download…");
                string actual = await Task.Run(() =>
                {
                    using var fs = File.OpenRead(archive);
                    return Convert.ToHexString(SHA512.HashData(fs));
                }, cancel);
                if (!actual.Equals(checksum, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("The download is damaged (its checksum does not match). Please try again.");
            }

            await InstallFromArchiveAsync(archive, pair, edition, headwords, progress, cancel);
        }
        finally
        {
            try { File.Delete(archive); } catch { }
        }
    }

    /// <summary>Unpacks a FreeDict "dictd" archive (.tar.xz) and builds the index Wortfang reads.</summary>
    public async Task InstallFromArchiveAsync(string archive, string pair, string edition, int headwords, IProgress<string> progress, CancellationToken cancel)
    {
        string work = Path.Combine(Root, pair + ".installing");
        string final = Path.Combine(Root, pair);
        await Task.Run(() =>
        {
            if (Directory.Exists(work)) Directory.Delete(work, true);
            Directory.CreateDirectory(work);

            progress.Report("Unpacking…");
            string rawIndex = Path.Combine(work, "raw.index");
            bool haveIndex = false, haveData = false;
            using (var file = File.OpenRead(archive))
            using (var xz = new XZStream(file))
            using (var tar = new TarReader(xz))
            {
                while (tar.GetNextEntry() is { } item)
                {
                    cancel.ThrowIfCancellationRequested();
                    if (item.EntryType is not (TarEntryType.RegularFile or TarEntryType.V7RegularFile) || item.DataStream == null) continue;
                    // Fixed names of our own choosing: nothing in the archive decides where a file is written.
                    string name = Path.GetFileName(item.Name);
                    string? saveAs = name.EndsWith(".index", StringComparison.OrdinalIgnoreCase) ? "raw.index"
                        : name.EndsWith(".dict.dz", StringComparison.OrdinalIgnoreCase) ? "dict.dz"
                        : name is "COPYING" or "LICENSE" or "AUTHORS" or "README" ? name + ".txt"
                        : null;
                    if (saveAs == null) continue;
                    using var to = File.Create(Path.Combine(work, saveAs));
                    item.DataStream.CopyTo(to);
                    haveIndex |= saveAs == "raw.index";
                    haveData |= saveAs == "dict.dz";
                }
            }
            if (!haveIndex || !haveData) throw new InvalidDataException("The download does not contain a dictionary in the expected format.");
            ReadDictzipHeader(Path.Combine(work, "dict.dz")); // fail now, not at the first lookup

            progress.Report("Building the index…");
            var lines = new List<(byte[] key, long offset, int length)>();
            foreach (var line in File.ReadLines(rawIndex, Encoding.UTF8))
            {
                var parts = line.Split('\t');
                if (parts.Length < 3) continue;
                string key = Norm(parts[0]);
                if (key.Length == 0 || key.StartsWith("00database", StringComparison.Ordinal)) continue;
                lines.Add((Encoding.UTF8.GetBytes(key), Base64Number(parts[1]), (int)Base64Number(parts[2])));
            }
            cancel.ThrowIfCancellationRequested();
            lines.Sort((a, b) =>
            {
                int order = a.key.AsSpan().SequenceCompareTo(b.key);
                return order != 0 ? order : a.offset.CompareTo(b.offset);
            });
            using (var index = new StreamWriter(Path.Combine(work, "index.tsv"), false, new UTF8Encoding(false)) { NewLine = "\n" })
                foreach (var (key, offset, length) in lines)
                    index.WriteLine($"{Encoding.UTF8.GetString(key)}\t{offset}\t{length}");
            File.Delete(rawIndex);

            int count = headwords > 0 ? headwords : lines.Select(l => Encoding.UTF8.GetString(l.key)).Distinct().Count();
            Json.Write(Path.Combine(work, "info.json"), new DictionaryInfo { Pair = pair, Edition = edition, Headwords = count, Installed = DateTime.Now });

            lock (_gate)
            {
                _loaded.Remove(pair);
                if (Directory.Exists(final)) Directory.Delete(final, true);
                Directory.Move(work, final);
            }
        }, cancel);
    }

    /// <summary>The dictd index writes numbers in base 64, most significant digit first.</summary>
    private static long Base64Number(string digits)
    {
        const string alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        long value = 0;
        foreach (char c in digits.Trim())
        {
            int digit = alphabet.IndexOf(c);
            if (digit < 0) throw new FormatException("Unexpected character in the dictionary index.");
            value = value * 64 + digit;
        }
        return value;
    }

    public void Remove(string source, string target)
    {
        string? pair = PairFor(source, target);
        if (pair == null) return;
        lock (_gate)
        {
            _loaded.Remove(pair);
            string dir = Path.Combine(Root, pair);
            if (Directory.Exists(dir)) Directory.Delete(dir, true);
        }
    }
}

/// <summary>Guesses at the dictionary form of an inflected word, for dictionaries that list only that form.</summary>
internal static class WordForms
{
    private static readonly string[] GermanEndings = { "en", "em", "er", "es", "e", "n", "s", "ere", "eren", "erer", "eres", "ste", "sten", "ster", "stes" };
    private static readonly string[] GermanVerbEndings = { "t", "et", "st", "est", "te", "ten", "tet", "test", "e" };

    /// <summary>Forms to try, likeliest first. They are guesses; only one that the dictionary really lists is used.</summary>
    public static IEnumerable<string> Candidates(string word, string language)
    {
        var seen = new HashSet<string> { word };
        IEnumerable<string> all = language switch
        {
            "de" => German(word),
            "en" => English(word),
            _ => Array.Empty<string>(),
        };
        foreach (var candidate in all)
            if (candidate.Length >= 3 && seen.Add(candidate)) yield return candidate;
    }

    private static IEnumerable<string> German(string w)
    {
        // "ordentliche" → "ordentlich", "Räubers" → "Räuber"
        foreach (var ending in GermanEndings)
            if (w.EndsWith(ending, StringComparison.Ordinal)) yield return w[..^ending.Length];
        // "schuldet" → "schulden", "nennst" → "nennen"
        foreach (var ending in GermanVerbEndings)
            if (w.EndsWith(ending, StringComparison.Ordinal))
            {
                string stem = w[..^ending.Length];
                yield return stem + "en";
                yield return stem + "n";
            }
        // "gemacht" → "machen"
        if (w.StartsWith("ge", StringComparison.Ordinal) && w.EndsWith('t') && w.Length > 5) yield return w[2..^1] + "en";
    }

    private static IEnumerable<string> English(string w)
    {
        if (w.EndsWith("ies", StringComparison.Ordinal)) yield return w[..^3] + "y";
        foreach (var ending in new[] { "es", "s", "ed", "ing", "d" })
            if (w.EndsWith(ending, StringComparison.Ordinal))
            {
                yield return w[..^ending.Length];
                if (ending is "ed" or "ing") yield return w[..^ending.Length] + "e";
            }
    }
}
