import Combine
import Foundation

/// Reads and writes the JSON files in the data folder. The format matches the Windows app, so a word list
/// can be carried from one to the other.
public enum Json {
    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes] // keep ä ö ü ß readable in the files
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(formatDate(date))
        }
        return e
    }()

    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            guard let date = parseDate(s) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not a date: \(s)")
            }
            return date
        }
        return d
    }()

    public static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard var data = try? Data(contentsOf: url) else { return nil }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data = data.dropFirst(3) } // .NET writes a byte order mark
        return try? decoder.decode(T.self, from: Data(data))
    }

    /// Writes through a temp file so a crash can never leave a half-written list behind.
    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private static let localFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX"
        f.timeZone = .current
        return f
    }()

    private static let unzoned: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        f.timeZone = .current
        return f
    }()

    /// Local time with its offset, as .NET writes DateTime.Now: "2026-12-21T10:15:30.123+01:00".
    public static func formatDate(_ date: Date) -> String { localFormat.string(from: date) }

    /// Accepts what .NET writes: any number of fraction digits, with or without an offset.
    public static func parseDate(_ text: String) -> Date? {
        var s = text
        var fraction = 0.0
        if let r = s.range(of: #"\.\d+"#, options: .regularExpression) {
            fraction = Double("0" + s[r]) ?? 0
            s.removeSubrange(r)
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) ?? unzoned.date(from: s) { return d.addingTimeInterval(fraction) }
        return nil
    }
}

public final class AppSettings: Codable {
    /// ⌥T, the Mac twin of Alt + T on Windows. Carbon key code and modifier flags.
    public static let defaultHotkeyKeyCode: UInt32 = 0x11 // kVK_ANSI_T
    public static let defaultHotkeyModifiers: UInt32 = 0x0800 // optionKey

    public var macHotkeyKeyCode: UInt32 = AppSettings.defaultHotkeyKeyCode
    public var macHotkeyModifiers: UInt32 = AppSettings.defaultHotkeyModifiers
    /// A mouse button as the hotkey instead of a key: 2 middle, 3 back, 4 forward. 0 = a key.
    public var macHotkeyMouseButton = 0
    public var closeOnEmptyClick = false // a click that hits no word, card or bar closes the overlay
    public var sourceLang = "de"
    public var targetLang = "en"
    public var ocrScale = 0.0 // 0 = automatic
    public var dim = 0.3
    public var voice: String?
    public var trayHintShown = false

    public init() {}

    // The Windows app's own hotkey fields (HotkeyModifiers, HotkeyVk) use Windows key codes; the Mac keeps its own.
    private enum CodingKeys: String, CodingKey {
        case macHotkeyKeyCode = "MacHotkeyKeyCode", macHotkeyModifiers = "MacHotkeyModifiers", macHotkeyMouseButton = "MacHotkeyMouseButton"
        case closeOnEmptyClick = "CloseOnEmptyClick", sourceLang = "SourceLang", targetLang = "TargetLang"
        case ocrScale = "OcrScale", dim = "Dim", voice = "Voice", trayHintShown = "TrayHintShown"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        macHotkeyKeyCode = try c.decodeIfPresent(UInt32.self, forKey: .macHotkeyKeyCode) ?? macHotkeyKeyCode
        macHotkeyModifiers = try c.decodeIfPresent(UInt32.self, forKey: .macHotkeyModifiers) ?? macHotkeyModifiers
        macHotkeyMouseButton = try c.decodeIfPresent(Int.self, forKey: .macHotkeyMouseButton) ?? macHotkeyMouseButton
        closeOnEmptyClick = try c.decodeIfPresent(Bool.self, forKey: .closeOnEmptyClick) ?? closeOnEmptyClick
        sourceLang = try c.decodeIfPresent(String.self, forKey: .sourceLang) ?? sourceLang
        targetLang = try c.decodeIfPresent(String.self, forKey: .targetLang) ?? targetLang
        ocrScale = try c.decodeIfPresent(Double.self, forKey: .ocrScale) ?? ocrScale
        dim = try c.decodeIfPresent(Double.self, forKey: .dim) ?? dim
        voice = try c.decodeIfPresent(String.self, forKey: .voice)
        trayHintShown = try c.decodeIfPresent(Bool.self, forKey: .trayHintShown) ?? trayHintShown
    }

    public static func load(from url: URL) -> AppSettings { Json.read(AppSettings.self, from: url) ?? AppSettings() }
    public func save(to url: URL) { try? Json.write(self, to: url) }
}

public final class VocabEntry: Codable, Identifiable {
    public var word = ""
    public var article = ""
    public var articlePrefix: String { article.isEmpty ? "" : article + " " }
    public var baseForm: String?
    public var translation = ""
    public var details = ""
    public var context = ""
    public var contextTranslation = ""
    public var source = ""
    public var lang = "de"
    public var added = Date()
    public var right = 0
    public var wrong = 0

    public init(word: String = "", lang: String = "de") {
        self.word = word
        self.lang = lang
    }

    private enum CodingKeys: String, CodingKey {
        case word = "Word", article = "Article", baseForm = "BaseForm", translation = "Translation", details = "Details"
        case context = "Context", contextTranslation = "ContextTranslation", source = "Source", lang = "Lang"
        case added = "Added", right = "Right", wrong = "Wrong"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        word = try c.decodeIfPresent(String.self, forKey: .word) ?? ""
        article = try c.decodeIfPresent(String.self, forKey: .article) ?? ""
        baseForm = try c.decodeIfPresent(String.self, forKey: .baseForm)
        translation = try c.decodeIfPresent(String.self, forKey: .translation) ?? ""
        details = try c.decodeIfPresent(String.self, forKey: .details) ?? ""
        context = try c.decodeIfPresent(String.self, forKey: .context) ?? ""
        contextTranslation = try c.decodeIfPresent(String.self, forKey: .contextTranslation) ?? ""
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        lang = try c.decodeIfPresent(String.self, forKey: .lang) ?? "de"
        added = (try? c.decodeIfPresent(Date.self, forKey: .added)) ?? Date()
        right = try c.decodeIfPresent(Int.self, forKey: .right) ?? 0
        wrong = try c.decodeIfPresent(Int.self, forKey: .wrong) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(word, forKey: .word)
        try c.encode(article, forKey: .article)
        try c.encode(baseForm, forKey: .baseForm)
        try c.encode(translation, forKey: .translation)
        try c.encode(details, forKey: .details)
        try c.encode(context, forKey: .context)
        try c.encode(contextTranslation, forKey: .contextTranslation)
        try c.encode(source, forKey: .source)
        try c.encode(lang, forKey: .lang)
        try c.encode(added, forKey: .added)
        try c.encode(right, forKey: .right)
        try c.encode(wrong, forKey: .wrong)
    }
}

/// The learning list. Lives in one JSON file and saves after every change.
public final class VocabStore: ObservableObject {
    @Published public private(set) var items: [VocabEntry] = []
    private var byKey: [String: VocabEntry] = [:]
    public let fileURL: URL?

    public init(fileURL: URL?) {
        self.fileURL = fileURL
    }

    public static func load(from url: URL) -> VocabStore {
        let store = VocabStore(fileURL: url)
        for e in Json.read([VocabEntry].self, from: url) ?? [] {
            let key = keyOf(e.word)
            if e.word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.byKey[key] != nil { continue }
            store.byKey[key] = e
            store.items.append(e)
        }
        return store
    }

    public static func keyOf(_ word: String) -> String { word.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    public func contains(_ word: String) -> Bool { byKey[Self.keyOf(word)] != nil }

    public func add(_ entry: VocabEntry) {
        let key = Self.keyOf(entry.word)
        if let old = byKey[key] { items.removeAll { $0 === old } }
        byKey[key] = entry
        items.append(entry)
        save()
    }

    public func remove(_ word: String) {
        guard let old = byKey.removeValue(forKey: Self.keyOf(word)) else { return }
        items.removeAll { $0 === old }
        save()
    }

    /// Saves after an entry was changed in place, and lets views know.
    public func save() {
        objectWillChange.send()
        guard let fileURL else { return }
        try? Json.write(items, to: fileURL)
    }

    /// Tab-separated text that Anki (File → Import) and spreadsheets read directly.
    public func exportTsv() -> String {
        func cell(_ s: String?) -> String {
            (s ?? "").replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        }
        var out = ""
        for e in items.sorted(by: { $0.added < $1.added }) {
            out += [cell(e.articlePrefix + e.word), cell(e.translation), cell(e.context), cell(e.contextTranslation)].joined(separator: "\t") + "\n"
        }
        return out
    }
}
