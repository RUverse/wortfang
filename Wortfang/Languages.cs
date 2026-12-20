namespace Wortfang;

/// <summary>A language the player can learn: what the game is written in.</summary>
/// <param name="Code">Two-letter code, used for Windows text recognition, voices and the translator.</param>
/// <param name="Sample">A line to try the overlay on when no game is open.</param>
public sealed record LearnLanguage(string Code, string Name, string Sample);

/// <summary>
/// The languages offered in Settings. To add one, append it to <see cref="Learnable"/>: it works as long as
/// Windows has text recognition (OCR) for it and its words are separated by spaces.
/// </summary>
public static class Languages
{
    public static readonly LearnLanguage[] Learnable =
    {
        new("de", "German", "„Der alte Händler wartet schon seit Stunden am Stadttor auf dich. Beeil dich, bevor die Wachen die Brücke hochziehen!“"),
        new("en", "English", "“The old merchant has been waiting for you at the city gate for hours. Hurry, before the guards raise the bridge!”"),
        new("fr", "French", "« Le vieux marchand t'attend depuis des heures à la porte de la ville. Dépêche-toi, avant que les gardes ne lèvent le pont ! »"),
        new("es", "Spanish", "«El viejo mercader te espera desde hace horas en la puerta de la ciudad. ¡Date prisa, antes de que los guardias levanten el puente!»"),
        new("it", "Italian", "«Il vecchio mercante ti aspetta da ore alla porta della città. Sbrigati, prima che le guardie alzino il ponte!»"),
        new("pt", "Portuguese", "«O velho mercador espera por ti há horas no portão da cidade. Despacha-te, antes que os guardas levantem a ponte!»"),
        new("nl", "Dutch", "“De oude koopman wacht al uren op je bij de stadspoort. Schiet op, voordat de wachters de brug ophalen!”"),
        new("pl", "Polish", "„Stary kupiec czeka na ciebie od godzin przy bramie miasta. Pospiesz się, zanim strażnicy podniosą most!”"),
        new("ru", "Russian", "«Старый торговец уже несколько часов ждёт тебя у городских ворот. Поторопись, пока стражники не подняли мост!»"),
        new("tr", "Turkish", "“Yaşlı tüccar saatlerdir şehir kapısında seni bekliyor. Acele et, muhafızlar köprüyü kaldırmadan önce!”"),
    };

    /// <summary>Languages a word can be translated into.</summary>
    public static readonly KeyValuePair<string, string>[] Targets =
    {
        new("en", "English"), new("de", "German"), new("fa", "Persian (فارسی)"), new("ar", "Arabic"), new("tr", "Turkish"),
        new("fr", "French"), new("es", "Spanish"), new("it", "Italian"), new("pt", "Portuguese"),
        new("nl", "Dutch"), new("pl", "Polish"), new("ru", "Russian"), new("uk", "Ukrainian"),
        new("hi", "Hindi"), new("zh-CN", "Chinese (Simplified)"), new("ja", "Japanese"), new("ko", "Korean"),
    };

    public static LearnLanguage Get(string code) =>
        Learnable.FirstOrDefault(l => l.Code == code) ?? new LearnLanguage(code, code, "");

    public static string NameOf(string code) => Get(code).Name;

    /// <summary>What to tell someone whose Windows cannot read the chosen language yet.</summary>
    public static string MissingOcrHelp(string code) =>
        $"Windows can't read {NameOf(code)} text yet. Open Windows Settings → Time & language → Language & region → Add a language, " +
        $"add {NameOf(code)}, then restart Wortfang.";
}
