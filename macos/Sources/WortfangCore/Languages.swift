/// A language the player can learn: what the game is written in.
/// - Code: two-letter code, used for text recognition, voices and the translator.
/// - Sample: a line to try the overlay on when no game is open.
public struct LearnLanguage: Equatable {
    public let code: String
    public let name: String
    public let sample: String
}

/// The languages offered in Settings. Kept in step with Wortfang/Languages.cs in the Windows app. A language works
/// as long as macOS has text recognition for it and its words are separated by spaces.
public enum Languages {
    public static let learnable: [LearnLanguage] = [
        .init(code: "de", name: "German", sample: "„Der alte Händler wartet schon seit Stunden am Stadttor auf dich. Beeil dich, bevor die Wachen die Brücke hochziehen!“"),
        .init(code: "en", name: "English", sample: "“The old merchant has been waiting for you at the city gate for hours. Hurry, before the guards raise the bridge!”"),
        .init(code: "fr", name: "French", sample: "« Le vieux marchand t'attend depuis des heures à la porte de la ville. Dépêche-toi, avant que les gardes ne lèvent le pont ! »"),
        .init(code: "es", name: "Spanish", sample: "«El viejo mercader te espera desde hace horas en la puerta de la ciudad. ¡Date prisa, antes de que los guardias levanten el puente!»"),
        .init(code: "it", name: "Italian", sample: "«Il vecchio mercante ti aspetta da ore alla porta della città. Sbrigati, prima che le guardie alzino il ponte!»"),
        .init(code: "pt", name: "Portuguese", sample: "«O velho mercador espera por ti há horas no portão da cidade. Despacha-te, antes que os guardas levantem a ponte!»"),
        .init(code: "nl", name: "Dutch", sample: "“De oude koopman wacht al uren op je bij de stadspoort. Schiet op, voordat de wachters de brug ophalen!”"),
        .init(code: "pl", name: "Polish", sample: "„Stary kupiec czeka na ciebie od godzin przy bramie miasta. Pospiesz się, zanim strażnicy podniosą most!”"),
        .init(code: "ru", name: "Russian", sample: "«Старый торговец уже несколько часов ждёт тебя у городских ворот. Поторопись, пока стражники не подняли мост!»"),
        .init(code: "tr", name: "Turkish", sample: "“Yaşlı tüccar saatlerdir şehir kapısında seni bekliyor. Acele et, muhafızlar köprüyü kaldırmadan önce!”"),
    ]

    /// Languages a word can be translated into.
    public static let targets: [(code: String, name: String)] = [
        ("en", "English"), ("de", "German"), ("fa", "Persian (فارسی)"), ("ar", "Arabic"), ("tr", "Turkish"),
        ("fr", "French"), ("es", "Spanish"), ("it", "Italian"), ("pt", "Portuguese"),
        ("nl", "Dutch"), ("pl", "Polish"), ("ru", "Russian"), ("uk", "Ukrainian"),
        ("hi", "Hindi"), ("zh-CN", "Chinese (Simplified)"), ("ja", "Japanese"), ("ko", "Korean"),
    ]

    public static func get(_ code: String) -> LearnLanguage {
        learnable.first { $0.code == code } ?? LearnLanguage(code: code, name: code, sample: "")
    }

    public static func nameOf(_ code: String) -> String { get(code).name }
}
