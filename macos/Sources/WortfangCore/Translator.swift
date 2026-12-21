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
    /// The answer came from the downloaded dictionary, not the online translator. Never stored.
    public var offline = false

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

/// Every translation service answered "too many requests"; nothing is wrong with the connection.
public struct TranslatorBusyError: LocalizedError {
    public init() {}
    public var errorDescription: String? { "The translation services are limiting requests right now." }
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

    // Google's free endpoint under two client names. Google limits each one separately, so when one answers
    // "429 Too Many Requests" (which can last hours for an address) the other usually still works.
    private static let routes = [
        "https://translate.googleapis.com/translate_a/single?client=gtx",
        "https://clients5.google.com/translate_a/single?client=dict-chrome-ex",
    ]
    private static let rest: TimeInterval = 600
    private static let shortRest: TimeInterval = 60
    private var restUntil = [Date](repeating: .distantPast, count: Translator.routes.count)

    private static let browserAgent = "Mozilla/5.0"
    private static let ownAgent = "Wortfang/1.0 (language-learning overlay)"

    /// The downloadable dictionary that answers when the online translator cannot.
    public let offline: OfflineDictionary

    /// Pretend there is no internet, so the self-tests can exercise the offline dictionary.
    public static var forceOffline = false

    /// - Parameter languages: the language being learned and the one to translate into, read at each lookup.
    public init(cacheURL: URL?, dictionaryRoot: URL? = nil, languages: @escaping () -> (source: String, target: String)) {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        session = URLSession(configuration: config)
        self.cacheURL = cacheURL
        self.languages = languages
        offline = OfflineDictionary(root: dictionaryRoot)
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

        let query = "&sl=\(sl)&tl=\(tl)&dt=t&dt=bd&dj=1&q=\(Self.escape(text))"
        var limited = false
        var failure: Error?

        // Routes that recently refused go last, so a limited one costs a request only once every few minutes.
        let now = Date()
        let rests = restTimes()
        let allResting = rests.allSatisfy { $0 > now }

        // With every route down a moment ago, answer from the downloaded dictionary straight away instead of
        // making each click wait for the network to fail again.
        var askedLocal = false
        if allResting || Self.forceOffline {
            askedLocal = true
            if let local = offline.lookup(text, source: sl, target: tl) { return local }
        }

        let order = rests.indices.sorted { (rests[$0] > now ? 1 : 0, $0) < (rests[$1] > now ? 1 : 0, $1) }
        for i in order {
            if Self.forceOffline {
                failure = URLError(.notConnectedToInternet)
                break
            }
            do {
                var request = URLRequest(url: URL(string: Self.routes[i] + query)!)
                request.setValue(Self.browserAgent, forHTTPHeaderField: "User-Agent")
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 200
                if status == 429 || status == 403 || status >= 500 {
                    limited = limited || status == 429
                    setRest(i, Self.rest)
                    failure = URLError(.badServerResponse)
                    continue
                }
                if !(200..<300).contains(status) { throw URLError(.badServerResponse) }
                let result = try Self.parse(data)
                store(key, result)
                return result
            } catch {
                failure = error
                setRest(i, Self.shortRest)
            }
        }

        // No online answer. The downloaded dictionary knows single words and set phrases, with their other
        // meanings, which is more than the last resort below does. Its answers are not remembered either.
        if !askedLocal, let local = offline.lookup(text, source: sl, target: tl) { return local }
        if Self.forceOffline { throw failure ?? URLError(.notConnectedToInternet) }

        // Last resort: a different service altogether. It knows no dictionary forms, so its answers are not
        // remembered; the next lookup asks Google again.
        if let plain = await fromMyMemory(text, sl, tl) { return plain }

        if limited { throw TranslatorBusyError() }
        throw failure ?? URLError(.cannotConnectToHost)
    }

    private func fromMyMemory(_ text: String, _ sl: String, _ tl: String) async -> TranslationResult? {
        if text.count > 450 { return nil } // its limit for one request
        guard let url = URL(string: "https://api.mymemory.translated.net/get?q=\(Self.escape(text))&langpair=\(Self.escape(sl))%7C\(Self.escape(tl))"),
              let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return Self.parseMyMemory(data)
    }

    /// MyMemory's answer, or nil when it refused or had nothing.
    public static func parseMyMemory(_ data: Data) -> TranslationResult? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let status = root["responseStatus"], "\(status)" != "200" { return nil }
        guard let translated = (root["responseData"] as? [String: Any])?["translatedText"] as? String else { return nil }
        let text = translated.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : TranslationResult(text: text)
    }

    /// der/die/das for a German noun, from German Wiktionary. Returns nil when the word is not a noun
    /// (or not German). Inflected forms such as "Straßen" resolve to their base form ("die Straße").
    public func article(_ word: String) async -> ArticleInfo? {
        let (sl, tl) = languages()
        guard sl == "de", word.count >= 2, word.first!.isUppercase,
              word.allSatisfy({ $0.isLetter || $0 == "-" }) else { return nil }

        let key = "article|" + word
        if let hit = cached(key) { return hit.text.isEmpty ? nil : ArticleInfo(article: hit.text, baseForm: hit.baseForm) }

        // Wiktionary is the better authority on gender, so it is asked first. The downloaded dictionary steps in
        // when Wiktionary cannot be reached, and when it has no page for the word.
        let local = { self.offline.article(word, source: sl, target: tl) }

        var article = ""
        var via: String?
        do {
            if Self.forceOffline { throw URLError(.notConnectedToInternet) }
            let found = try await genderFromWiktionary(word)
            article = found.0
            if article.isEmpty, let baseForm = found.1, baseForm != word {
                article = try await genderFromWiktionary(baseForm).0
                via = baseForm
            }
        } catch {
            return local() // not remembered: Wiktionary gets another chance next time
        }

        if article.isEmpty, let found = local() {
            article = found.article
            via = found.baseForm
        }
        store(key, TranslationResult(text: article, baseForm: article.isEmpty ? nil : via))
        return article.isEmpty ? nil : ArticleInfo(article: article, baseForm: via)
    }

    // ───────────────────────── Definitions ─────────────────────────

    /// Definitions are offered for the words of a translation, which only English Wiktionary can explain.
    public var canDefine: Bool { languages().target == "en" }

    /// What an English word means, from English Wiktionary. `text` is a note such as "plural of elegy", `baseForm` the
    /// word the definitions belong to, `dict` the definitions by part of speech. Nil if the word has no entry.
    /// Throws if Wiktionary cannot be reached.
    public func define(_ word: String) async throws -> TranslationResult? {
        let word = word.trimmingCharacters(in: .whitespacesAndNewlines)
        if word.isEmpty { return nil }
        let key = "define|" + word
        if let hit = cached(key) { return hit.dict.isEmpty ? nil : hit }
        if Self.forceOffline { throw URLError(.notConnectedToInternet) }

        let hasUpper = word.contains(where: \.isUppercase)
        var (groups, baseForm, note) = try await definitions(word)
        if groups.isEmpty && hasUpper { (groups, baseForm, note) = try await definitions(word.lowercased()) }

        var result = TranslationResult(baseForm: hasUpper && !groups.isEmpty ? word.lowercased() : word)
        if let baseForm, groups.isEmpty {
            // "elegies" is only "plural of elegy": show that, with what an elegy is.
            let ofBase = try await definitions(baseForm).groups
            if !ofBase.isEmpty {
                result.text = note
                result.baseForm = baseForm
                groups = ofBase
            }
        }
        result.dict = groups
        store(key, result)
        return groups.isEmpty ? nil : result
    }

    private func definitions(_ word: String) async throws -> (groups: [DictGroup], baseForm: String?, note: String) {
        let url = URL(string: "https://en.wiktionary.org/api/rest_v1/page/definition/" + Self.escape(word.replacingOccurrences(of: " ", with: "_")))!
        var request = URLRequest(url: url)
        request.setValue(Self.ownAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        if status == 404 { return ([], nil, "") }
        if !(200..<300).contains(status) { throw URLError(.badServerResponse) }
        return Self.parseDefinitions(data)
    }

    private static let defNoise = try! NSRegularExpression(pattern: #"<style.*?</style>|<!--.*?-->|<span class="defdate".*?</span>"#, options: .dotMatchesLineSeparators)
    private static let defTags = try! NSRegularExpression(pattern: #"<[^>]+>"#)
    private static let formOf = try! NSRegularExpression(pattern: ##"form-of-definition-link.*?title="([^"#]+)""##, options: .dotMatchesLineSeparators)
    private static let whitespace = try! NSRegularExpression(pattern: #"\s+"#)
    private static let entity = try! NSRegularExpression(pattern: #"&(#[0-9]+|#[xX][0-9a-fA-F]+|[a-zA-Z]+);"#)

    /// Reads English Wiktionary's definition API: up to three parts of speech with three definitions each, and for a
    /// word that is only a form of another ("plural of elegy") that other word and the note.
    public static func parseDefinitions(_ data: Data) -> (groups: [DictGroup], baseForm: String?, note: String) {
        var groups: [DictGroup] = []
        var baseForm: String?
        var note = ""
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let english = root["en"] as? [[String: Any]] else { return (groups, nil, note) }

        for entry in english {
            let pos = (entry["partOfSpeech"] as? String ?? "").lowercased()
            var index = groups.firstIndex { $0.pos == pos }
            guard let definitions = entry["definitions"] as? [[String: Any]] else { continue }
            for definition in definitions {
                let html = definition["definition"] as? String ?? ""
                var text = htmlDecode(replace(defTags, in: replace(defNoise, in: html, with: ""), with: ""))
                text = replace(whitespace, in: text, with: " ").trimmingCharacters(in: .whitespaces)
                if text.isEmpty { continue }
                if let m = formOf.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)), let r = Range(m.range(at: 1), in: html) {
                    if baseForm == nil {
                        baseForm = htmlDecode(String(html[r]))
                        note = String(text.reversed().drop(while: { $0 == "." }).reversed())
                    }
                    continue // "plural of elegy" is a pointer, not a definition
                }
                if index == nil {
                    groups.append(DictGroup(pos: pos))
                    index = groups.count - 1
                }
                if groups[index!].terms.count < 3 { groups[index!].terms.append(text) }
            }
        }
        return (Array(groups.prefix(3)), baseForm, note)
    }

    private static func replace(_ regex: NSRegularExpression, in s: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    /// Turns &amp;, &#233; and the like back into the characters they stand for.
    public static func htmlDecode(_ s: String) -> String {
        guard s.contains("&") else { return s }
        let named: [String: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}", "ndash": "–", "mdash": "—"]
        var out = ""
        var last = s.startIndex
        for m in entity.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let whole = Range(m.range, in: s), let body = Range(m.range(at: 1), in: s) else { continue }
            out += s[last..<whole.lowerBound]
            let name = String(s[body])
            var replacement: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                replacement = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if name.hasPrefix("#") {
                replacement = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                replacement = named[name]
            }
            out += replacement ?? String(s[whole])
            last = whole.upperBound
        }
        out += s[last...]
        return out
    }

    private func genderFromWiktionary(_ title: String) async throws -> (String, String?) {
        let url = URL(string: "https://de.wiktionary.org/w/api.php?action=query&prop=revisions&rvprop=content&rvslots=main&format=json&formatversion=2&redirects=1&titles=" + Self.escape(title))!
        var request = URLRequest(url: url)
        request.setValue(Self.ownAgent, forHTTPHeaderField: "User-Agent")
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

    private func restTimes() -> [Date] {
        gate.lock()
        defer { gate.unlock() }
        return restUntil
    }

    private func setRest(_ route: Int, _ duration: TimeInterval) {
        gate.lock()
        restUntil[route] = Date().addingTimeInterval(duration)
        gate.unlock()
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
