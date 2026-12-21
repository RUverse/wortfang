import Foundation

public struct DictGroup: Codable, Equatable {
    public var pos = ""
    public var terms: [String] = []

    public init(pos: String = "", terms: [String] = []) {
        self.pos = pos
        self.terms = terms
    }

    private enum CodingKeys: String, CodingKey { case pos = "Pos", terms = "Terms" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pos = try c.decodeIfPresent(String.self, forKey: .pos) ?? ""
        terms = try c.decodeIfPresent([String].self, forKey: .terms) ?? []
    }
}

public struct TranslationResult: Codable, Equatable {
    public var text = ""
    public var baseForm: String?
    public var dict: [DictGroup] = []

    public init(text: String = "", baseForm: String? = nil, dict: [DictGroup] = []) {
        self.text = text
        self.baseForm = baseForm
        self.dict = dict
    }

    private enum CodingKeys: String, CodingKey { case text = "Text", baseForm = "BaseForm", dict = "Dict" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        baseForm = try c.decodeIfPresent(String.self, forKey: .baseForm)
        dict = try c.decodeIfPresent([DictGroup].self, forKey: .dict) ?? []
    }
}

/// A noun's article. `baseForm` is set when the article belongs to the dictionary form rather than the word asked about.
public struct ArticleInfo: Equatable {
    public let article: String
    public let baseForm: String?
}

/// Looks words and sentences up with Google Translate's free web endpoint and remembers every answer on disk,
/// so a word you have met before appears instantly (and works offline). A port of Translator.cs.
public final class Translator {
    private let session: URLSession
    private var cache: [String: TranslationResult]
    private let gate = NSLock()
    private var saveQueued = false
    private let cacheURL: URL?
    private let languages: () -> (source: String, target: String)

    /// - Parameter languages: the language being learned and the one to translate into, read at each lookup.
    public init(cacheURL: URL?, languages: @escaping () -> (source: String, target: String)) {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        session = URLSession(configuration: config)
        self.cacheURL = cacheURL
        self.languages = languages
        cache = cacheURL.flatMap { Json.read([String: TranslationResult].self, from: $0) } ?? [:]
    }

    /// True for a word shouted in capitals, as on buttons and headings ("ANSTRENGEN").
    public static func isAllCaps(_ word: String) -> Bool {
        word.count > 1 && word.contains(where: \.isLetter) && !word.contains(where: \.isLowercase)
    }

    public static func titleCase(_ word: String) -> String {
        guard let first = word.first else { return word }
        return first.uppercased() + word.dropFirst().lowercased()
    }

    public func translateWord(_ word: String) async throws -> TranslationResult {
        if Self.isAllCaps(word) {
            // Capitals translate badly as written ("VERSCHRÄNKUNG" → "ENTRANCEMENT"). When they bring back no
            // dictionary entry, ask again spelled like an ordinary word.
            let caps = try await translate(word)
            if caps.dict.isEmpty { return try await translateWord(Self.titleCase(word)) }
            return TranslationResult(text: Self.isAllCaps(caps.text) ? caps.text.lowercased() : caps.text, baseForm: caps.baseForm, dict: caps.dict)
        }

        let r = try await translate(word)
        // A capitalised sentence opener ("Gehen wir!") sometimes comes back untranslated; retry in lower case.
        if r.dict.isEmpty, word.count > 1, word.first!.isUppercase, r.text.caseInsensitiveCompare(word) == .orderedSame {
            let lower = try await translate(word.lowercased())
            if lower.text.caseInsensitiveCompare(word) != .orderedSame { return lower }
        }
        return r
    }

    public func translate(_ text: String) async throws -> TranslationResult {
        let (sl, tl) = languages()
        let key = "\(sl)>\(tl)|\(text)"
        if let hit = cached(key) { return hit }

        let url = URL(string: "https://translate.googleapis.com/translate_a/single?client=gtx&sl=\(sl)&tl=\(tl)&dt=t&dt=bd&dj=1&q=\(Self.escape(text))")!
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let result = try Self.parse(try await fetch(request))
        store(key, result)
        return result
    }

    /// der/die/das for a German noun, from German Wiktionary. Returns nil when the word is not a noun
    /// (or not German). Inflected forms such as "Straßen" resolve to their base form ("die Straße").
    public func article(_ word: String) async throws -> ArticleInfo? {
        guard languages().source == "de", word.count >= 2, word.first!.isUppercase,
              word.allSatisfy({ $0.isLetter || $0 == "-" }) else { return nil }

        let key = "article|" + word
        if let hit = cached(key) { return hit.text.isEmpty ? nil : ArticleInfo(article: hit.text, baseForm: hit.baseForm) }

        var (article, baseForm) = try await genderFromWiktionary(word)
        var via: String?
        if article.isEmpty, let baseForm, baseForm != word {
            (article, _) = try await genderFromWiktionary(baseForm)
            via = baseForm
        }

        store(key, TranslationResult(text: article, baseForm: article.isEmpty ? nil : via))
        return article.isEmpty ? nil : ArticleInfo(article: article, baseForm: via)
    }

    private func genderFromWiktionary(_ title: String) async throws -> (String, String?) {
        let url = URL(string: "https://de.wiktionary.org/w/api.php?action=query&prop=revisions&rvprop=content&rvslots=main&format=json&formatversion=2&redirects=1&titles=" + Self.escape(title))!
        var request = URLRequest(url: url)
        request.setValue("Wortfang/1.0 (language-learning overlay)", forHTTPHeaderField: "User-Agent")
        let data = try await fetch(request)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let query = root["query"] as? [String: Any],
              let page = (query["pages"] as? [[String: Any]])?.first,
              let revision = (page["revisions"] as? [[String: Any]])?.first,
              let slots = revision["slots"] as? [String: Any],
              let main = slots["main"] as? [String: Any],
              let text = main["content"] as? String else { return ("", nil) }
        return Self.gender(fromWikitext: text)
    }

    /// Reads der/die/das and the base form from a German Wiktionary page.
    public static func gender(fromWikitext text: String) -> (article: String, baseForm: String?) {
        // Only the German entry counts; the page may also describe the same spelling in other languages.
        guard let start = text.range(of: "{{Sprache|Deutsch}}") else { return ("", nil) }
        let rest = text[start.lowerBound...]
        let german: Substring
        if let next = rest.dropFirst(5).range(of: #"\n== [^=]"#, options: .regularExpression) {
            german = text[start.lowerBound..<next.lowerBound]
        } else {
            german = rest
        }
        let g = String(german)

        var articles: [String] = []
        for m in matches(#"\|\s*Genus(?: \d)?\s*=\s*([mfn0])"#, in: g) {
            let a = switch m { case "m": "der"; case "f": "die"; case "n": "das"; default: "die" } // 0 = plural only
            if !articles.contains(a) { articles.append(a) }
        }
        let grund = matches(#"\{\{Grundformverweis Dekl\|([^}|]+)"#, in: g).first
        return (articles.joined(separator: "/"), grund?.trimmingCharacters(in: .whitespaces))
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: pattern)
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    }

    public static func parse(_ data: Data) throws -> TranslationResult {
        var result = TranslationResult()
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return result }

        if let sentences = root["sentences"] as? [[String: Any]] {
            result.text = sentences.compactMap { $0["trans"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let dict = root["dict"] as? [[String: Any]] {
            for d in dict {
                var group = DictGroup()
                group.pos = d["pos"] as? String ?? ""
                group.terms = Array(((d["terms"] as? [Any]) ?? []).prefix(6).compactMap { $0 as? String })
                if result.baseForm == nil, let bf = d["base_form"] as? String { result.baseForm = bf }
                if !group.terms.isEmpty { result.dict.append(group) }
            }
        }
        return result
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func escape(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s }

    private func fetch(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private func cached(_ key: String) -> TranslationResult? {
        gate.lock()
        defer { gate.unlock() }
        return cache[key]
    }

    private func store(_ key: String, _ value: TranslationResult) {
        gate.lock()
        cache[key] = value
        let start = !saveQueued
        saveQueued = true
        gate.unlock()
        guard start else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.gate.lock()
            self.saveQueued = false
            self.gate.unlock()
            self.flush() // the cache is a convenience; losing a write is harmless
        }
    }

    public func flush() {
        guard let cacheURL else { return }
        gate.lock()
        let copy = cache
        gate.unlock()
        try? Json.write(copy, to: cacheURL)
    }
}
