using System.Collections.ObjectModel;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Wortfang;

internal static class Json
{
    public static readonly JsonSerializerOptions Options = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping, // keep ä ö ü ß readable in the files
    };

    public static T? Read<T>(string path) where T : class
    {
        try
        {
            return File.Exists(path) ? JsonSerializer.Deserialize<T>(File.ReadAllText(path), Options) : null;
        }
        catch
        {
            return null;
        }
    }

    /// <summary>Writes through a temp file so a crash can never leave a half-written list behind.</summary>
    public static void Write<T>(string path, T value)
    {
        var tmp = path + ".tmp";
        File.WriteAllText(tmp, JsonSerializer.Serialize(value, Options), Encoding.UTF8);
        File.Move(tmp, path, overwrite: true);
    }
}

public sealed class AppSettings
{
    public const uint DefaultHotkeyModifiers = Native.MOD_ALT;
    public const int DefaultHotkeyVk = 0x54; // T

    public uint HotkeyModifiers { get; set; } = DefaultHotkeyModifiers;
    public int HotkeyVk { get; set; } = DefaultHotkeyVk;
    public bool CloseOnEmptyClick { get; set; } // a click that hits no word, card or bar closes the overlay
    public string SourceLang { get; set; } = "de";
    public string TargetLang { get; set; } = "en";
    public double OcrScale { get; set; } = 0; // 0 = automatic
    public double Dim { get; set; } = 0.3;
    public string? Voice { get; set; }
    public bool TrayHintShown { get; set; }

    private static string FilePath => Path.Combine(App.DataDir, "settings.json");
    public static AppSettings Load() => Json.Read<AppSettings>(FilePath) ?? new AppSettings();
    public void Save() => Json.Write(FilePath, this);
}

public sealed class VocabEntry
{
    public string Word { get; set; } = "";
    public string Article { get; set; } = "";
    [JsonIgnore] public string ArticlePrefix => string.IsNullOrEmpty(Article) ? "" : Article + " ";
    public string? BaseForm { get; set; }
    public string Translation { get; set; } = "";
    public string Details { get; set; } = "";
    public string Context { get; set; } = "";
    public string ContextTranslation { get; set; } = "";
    public string Source { get; set; } = "";
    public string Lang { get; set; } = "de";
    public DateTime Added { get; set; } = DateTime.Now;
    public int Right { get; set; }
    public int Wrong { get; set; }
}

/// <summary>The learning list. Lives in one JSON file and saves after every change.</summary>
public sealed class VocabStore
{
    public ObservableCollection<VocabEntry> Items { get; } = new();
    private readonly Dictionary<string, VocabEntry> _byKey = new();

    private static string FilePath => Path.Combine(App.DataDir, "wordlist.json");

    public static VocabStore Load()
    {
        var store = new VocabStore();
        foreach (var e in Json.Read<List<VocabEntry>>(FilePath) ?? new())
        {
            if (string.IsNullOrWhiteSpace(e.Word) || store._byKey.ContainsKey(KeyOf(e.Word))) continue;
            store._byKey[KeyOf(e.Word)] = e;
            store.Items.Add(e);
        }
        return store;
    }

    public static string KeyOf(string word) => word.Trim().ToLowerInvariant();

    public bool Contains(string word) => _byKey.ContainsKey(KeyOf(word));

    public void Add(VocabEntry entry)
    {
        var key = KeyOf(entry.Word);
        if (_byKey.TryGetValue(key, out var old)) Items.Remove(old);
        _byKey[key] = entry;
        Items.Add(entry);
        Save();
    }

    public void Remove(string word)
    {
        var key = KeyOf(word);
        if (!_byKey.Remove(key, out var old)) return;
        Items.Remove(old);
        Save();
    }

    public void Save() => Json.Write(FilePath, Items.ToList());

    /// <summary>Tab-separated file that Anki (File → Import) and spreadsheets read directly.</summary>
    public void ExportTsv(string path)
    {
        static string Cell(string? s) => (s ?? "").Replace('\t', ' ').Replace('\r', ' ').Replace('\n', ' ');
        var sb = new StringBuilder();
        foreach (var e in Items.OrderBy(i => i.Added))
            sb.Append(Cell(e.ArticlePrefix + e.Word)).Append('\t').Append(Cell(e.Translation)).Append('\t')
              .Append(Cell(e.Context)).Append('\t').Append(Cell(e.ContextTranslation)).Append('\n');
        File.WriteAllText(path, sb.ToString(), new UTF8Encoding(false));
    }
}
