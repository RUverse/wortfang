import CryptoKit
import Foundation
import zlib

/// What is known about a dictionary that has been downloaded.
public struct DictionaryInfo: Codable {
    public var pair = ""      // "deu-eng"
    public var edition = ""
    public var headwords = 0
    public var installed = Date()

    public init(pair: String, edition: String, headwords: Int, installed: Date = Date()) {
        self.pair = pair
        self.edition = edition
        self.headwords = headwords
        self.installed = installed
    }

    private enum CodingKeys: String, CodingKey { case pair = "Pair", edition = "Edition", headwords = "Headwords", installed = "Installed" }
}

public enum DictionaryError: LocalizedError {
    case noDictionary, damagedDownload, unexpectedFormat, damaged(String)

    public var errorDescription: String? {
        switch self {
        case .noDictionary: "FreeDict has no dictionary for this language pair."
        case .damagedDownload: "The download is damaged (its checksum does not match). Please try again."
        case .unexpectedFormat: "The download does not contain a dictionary in the expected format."
        case .damaged(let why): why
        }
    }
}

/// A downloadable dictionary from FreeDict (freedict.org), kept on disk and looked up locally. It answers single
/// words and set phrases when the online translator cannot: no internet, or the translator refusing requests.
/// The data stays compressed on disk and is never loaded whole: a lookup reads a few kilobytes.
/// A port of OfflineDictionary.cs in the Windows app.
public final class OfflineDictionary {
    private static let databaseURL = URL(string: "https://freedict.org/freedict-database.json")!
    private static let sparseStep = 64 // one index line in 64 is kept in memory as a signpost

    // FreeDict names its dictionaries with three-letter codes.
    private static let iso3: [String: String] = [
        "de": "deu", "en": "eng", "fr": "fra", "es": "spa", "it": "ita", "pt": "por", "nl": "nld",
        "pl": "pol", "ru": "rus", "tr": "tur", "fa": "fas", "ar": "ara", "uk": "ukr", "hi": "hin",
        "zh-CN": "zho", "ja": "jpn", "ko": "kor",
    ]

    private let gate = NSRecursiveLock()
    private var loaded: [String: Loaded?] = [:]
    /// The folder that holds one subfolder per installed dictionary. Nil means nothing is ever installed.
    public let root: URL?

    public init(root: URL?) {
        self.root = root
    }

    /// FreeDict's name for a language pair, or nil if it has no code for one of the two.
    public static func pairFor(_ source: String, _ target: String) -> String? {
        guard let a = iso3[source], let b = iso3[target] else { return nil }
        return "\(a)-\(b)"
    }

    public func installed(_ source: String, _ target: String) -> DictionaryInfo? { load(source, target)?.info }

    // ───────────────────────── Looking words up ─────────────────────────

    /// The dictionary's answer for a word or set phrase, or nil if it is not installed or does not know it.
    public func lookup(_ text: String, source: String, target: String) -> TranslationResult? {
        guard let dict = load(source, target) else { return nil }
        gate.lock()
        defer { gate.unlock() }
        do {
            var asked = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !asked.isEmpty else { return nil }
            let single = !asked.contains(where: \.isWhitespace)
            var entries = try gather(dict, asked, source, single)
            var baseForm: String?

            if entries.isEmpty && single {
                // Not listed as written: try the dictionary forms it could be an inflection of.
                for candidate in WordForms.candidates(Self.norm(asked), source) {
                    let form = asked.first!.isUppercase && !Translator.isAllCaps(asked) ? Translator.titleCase(candidate) : candidate
                    let found = try gather(dict, form, source, true)
                    // "wartet" must not land on the noun "Waren": a word written small is no capitalised noun.
                    if form.first!.isLowercase && !found.contains(where: { $0.pattern || ($0.headword.first?.isLowercase ?? false) }) { continue }
                    if found.isEmpty { continue }
                    entries = found
                    asked = form
                    baseForm = found.contains { $0.headword == form || $0.pattern } ? form
                        : found.first { Self.same($0.headword, form) }?.headword ?? form
                    break
                }
            }
            if entries.isEmpty { return nil }

            let plural = Self.readsAsPlural(entries, asked)
            let ranked = Self.rank(entries, asked, plural)
            guard let top = ranked.first(where: { !$0.terms.isEmpty }) else { return nil }
            if baseForm == nil && plural { baseForm = Self.pluralBase(ranked, asked) }
            if baseForm == nil && single { baseForm = Self.verbBase(top, asked) }

            var result = TranslationResult(text: top.terms.prefix(3).joined(separator: ", "), baseForm: baseForm)
            result.offline = true
            var groups: [(pos: String, entries: [Entry])] = []
            for e in ranked where !e.terms.isEmpty {
                if let i = groups.firstIndex(where: { $0.pos == e.pos }) { groups[i].entries.append(e) } else { groups.append((e.pos, [e])) }
            }
            for group in groups.prefix(3) {
                var terms: [String] = []
                for term in group.entries.flatMap(\.terms) where !terms.contains(where: { Self.same($0, term) }) {
                    terms.append(term)
                    if terms.count == 6 { break }
                }
                result.dict.append(DictGroup(pos: group.pos, terms: terms))
            }
            return result
        } catch {
            return nil // a damaged download must not break the card; the online route still works
        }
    }

    /// der/die/das for a German noun. For a plural ("Straßen") the article of its singular, named in `baseForm`.
    public func article(_ word: String, source: String, target: String) -> ArticleInfo? {
        guard source == "de", let dict = load(source, target) else { return nil }
        gate.lock()
        defer { gate.unlock() }
        do {
            let exact = try read(dict, Self.norm(word)).filter { $0.headword == word }
            if Self.readsAsPlural(exact, word), let singular = Self.pluralBase(exact, word) {
                let viaBase = Self.genders(try read(dict, Self.norm(singular)).filter { $0.headword == singular })
                if !viaBase.isEmpty { return ArticleInfo(article: viaBase, baseForm: singular) }
            }
            let own = Self.genders(exact)
            return own.isEmpty ? nil : ArticleInfo(article: own, baseForm: nil)
        } catch {
            return nil
        }
    }

    /// The gender most entries agree on. A second one is added only when several entries carry it ("der/das Gefallen"):
    /// a single stray entry is more often a slip in the data than a real second gender.
    private static func genders(_ entries: [Entry]) -> String {
        var groups: [(gender: String, count: Int, examples: Int, first: Int)] = []
        for (i, e) in entries.enumerated() where !e.gender.isEmpty && !e.plural {
            if let g = groups.firstIndex(where: { $0.gender == e.gender }) {
                groups[g].count += 1
                groups[g].examples = max(groups[g].examples, e.examples)
            } else {
                groups.append((e.gender, 1, e.examples, i))
            }
        }
        if groups.isEmpty { return "" }
        groups.sort { ($0.count, $0.examples, -$0.first) > ($1.count, $1.examples, -$1.first) }
        let total = groups.reduce(0) { $0 + $1.count }
        var chosen = [groups[0].gender]
        if groups.count > 1, groups[1].count >= 2, groups[1].count * 5 >= total * 2 { chosen.append(groups[1].gender) }
        return chosen.joined(separator: "/")
    }

    // German verbs are mostly filed with what they take: "jdn./etw. nennen", "jdm. etw. schulden", "sich anstrengen".
    private static let verbPatterns = ["etw", "jdn", "jdm", "sich", "jdnetw", "jdn etw", "jdm etw", "sich etw"]

    /// Everything filed under a word, including, for a German verb, the entries that name its objects.
    private func gather(_ dict: Loaded, _ asked: String, _ source: String, _ single: Bool) throws -> [Entry] {
        var entries = try read(dict, Self.norm(asked))
        if entries.isEmpty && asked.contains("-") { entries = try read(dict, Self.norm(asked.replacingOccurrences(of: "-", with: " "))) }
        if !single || source != "de" { return entries }

        // A capitalised word inside a sentence is a noun; anything else may be a verb.
        let nounLike = asked.first!.isUppercase && !Translator.isAllCaps(asked) && entries.contains { $0.headword == asked }
        if nounLike { return entries }
        let key = Self.norm(asked)
        for pattern in Self.verbPatterns {
            for entry in try read(dict, pattern + " " + key) {
                entry.pattern = true
                entries.append(entry)
            }
        }
        return entries
    }

    /// "Wachen" is both the plural of "Wache" and a noun of its own; go with what most entries say.
    private static func readsAsPlural(_ entries: [Entry], _ asked: String) -> Bool {
        var exact = entries.filter { $0.headword == asked }
        if exact.isEmpty { exact = entries.filter { same($0.headword, asked) } }
        let plural = exact.filter(\.plural).count, singular = exact.filter { !$0.plural && !$0.terms.isEmpty }.count
        return plural > 0 && plural >= singular
    }

    /// Best entry first: the word as asked, the fitting number, a general sense before a specialist one, well-documented senses first.
    private static func rank(_ entries: [Entry], _ asked: String, _ plural: Bool) -> [Entry] {
        func key(_ e: Entry, _ i: Int) -> [Int] {
            let tier = e.headword == asked || e.pattern ? 0 : same(e.headword, asked) ? 1 : 2
            return [
                tier,
                e.plural != plural ? 1 : 0,
                e.labelled ? 1 : 0,
                e.pos.isEmpty ? 1 : 0,             // bare verb forms and stray phrases carry no grammar
                -e.examples,
                e.intransitive && !e.pattern ? 0 : e.pattern ? 1 : 2, // "liegen" itself, then "jdn. nennen", then odd senses
                e.order,
                i,
            ]
        }
        return entries.enumerated()
            .map { (key($0.element, $0.offset), $0.element) }
            .sorted { $0.0.lexicographicallyPrecedes($1.0) }
            .map(\.1)
    }

    /// For a plural headword, the singular among its cross-references: the one it is all but a prefix of.
    private static func pluralBase(_ entries: [Entry], _ asked: String) -> String? {
        let word = Array(fold(asked.trimmingCharacters(in: .whitespaces)))
        var best: String?
        var bestScore = 0
        for entry in entries where entry.plural {
            for reference in entry.references where !reference.contains(" ") {
                let folded = Array(fold(reference))
                var same = 0
                while same < folded.count && same < word.count && folded[same] == word[same] { same += 1 }
                if same >= 3 && same >= folded.count - 2 && same > bestScore && !Self.same(reference, asked) {
                    best = reference
                    bestScore = same
                }
            }
        }
        return best
    }

    /// A verb form such as "ging" is listed bare, with its infinitive first among the cross-references ("gehen").
    private static func verbBase(_ top: Entry, _ asked: String) -> String? {
        if !top.pos.isEmpty || top.plural || !top.gender.isEmpty || top.pattern { return nil }
        let word = fold(asked)
        for reference in top.references.filter({ !$0.contains(" ") }).prefix(2) {
            let folded = fold(reference)
            if !folded.hasSuffix("n") || folded == word { continue }
            let stem = word.hasPrefix("ge") && word.count > 5 && !folded.hasPrefix("ge") ? String(word.dropFirst(2)) : word
            if let a = folded.first, let b = stem.first, a == b { return reference }
        }
        return nil
    }

    private static func fold(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "ä", with: "a").replacingOccurrences(of: "ö", with: "o")
            .replacingOccurrences(of: "ü", with: "u").replacingOccurrences(of: "ß", with: "ss")
    }

    private static func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }

    /// The form words take in the index: lower case, letters and digits only, single spaces.
    public static func norm(_ s: String) -> String {
        var out = ""
        var gap = false
        for c in s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if c.isLetter || c.isWholeNumber {
                if gap && !out.isEmpty { out.append(" ") }
                gap = false
                out.append(c)
            } else if c.isWhitespace {
                gap = true
            }
        }
        return out
    }

    // ───────────────────────── Reading the files ─────────────────────────

    private struct Loaded {
        let dir: URL
        let info: DictionaryInfo
        let signKeys: [[UInt8]]   // every sparseStep-th index key
        let signPos: [Int]        // and where its line starts in the index file
        let chunkLength: Int      // dictzip: uncompressed size of each chunk
        let chunkStart: [Int]     // dictzip: where each compressed chunk starts, plus the end

        var indexURL: URL { dir.appendingPathComponent("index.tsv") }
        var dataURL: URL { dir.appendingPathComponent("dict.dz") }
    }

    final class Entry {
        var headword = ""
        var pos = ""
        var gender = ""         // der, die, das
        var plural = false
        var labelled = false    // a specialist or dated sense, marked like "[adm.]" or "[obs.]"
        var pattern = false     // filed with its objects: "jdn./etw. nennen"
        var intransitive = false
        var examples = 0
        var order = 0
        var terms: [String] = []
        var references: [String] = []
    }

    private func load(_ source: String, _ target: String) -> Loaded? {
        guard let pair = Self.pairFor(source, target), let root else { return nil }
        gate.lock()
        defer { gate.unlock() }
        if let known = loaded[pair] { return known }
        var result: Loaded?
        let dir = root.appendingPathComponent(pair, isDirectory: true)
        let fm = FileManager.default
        if let info = Json.read(DictionaryInfo.self, from: dir.appendingPathComponent("info.json")),
           fm.fileExists(atPath: dir.appendingPathComponent("index.tsv").path),
           fm.fileExists(atPath: dir.appendingPathComponent("dict.dz").path) {
            do {
                let (keys, positions) = try Self.readSignposts(dir.appendingPathComponent("index.tsv"))
                let (chunkLength, chunkStart) = try Self.readDictzipHeader(dir.appendingPathComponent("dict.dz"))
                result = Loaded(dir: dir, info: info, signKeys: keys, signPos: positions, chunkLength: chunkLength, chunkStart: chunkStart)
            } catch {
                result = nil
            }
        }
        loaded.updateValue(result, forKey: pair)
        return result
    }

    private static func readSignposts(_ url: URL) throws -> ([[UInt8]], [Int]) {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var keys: [[UInt8]] = []
        var positions: [Int] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            var line = 0, start = 0
            while start < b.count {
                var end = start
                while end < b.count && b[end] != 10 { end += 1 }
                if line % sparseStep == 0 {
                    var tab = start
                    while tab < end && b[tab] != 9 { tab += 1 }
                    if tab > start && tab < end {
                        keys.append(Array(b[start..<tab]))
                        positions.append(start)
                    }
                }
                line += 1
                start = end + 1
            }
        }
        return (keys, positions)
    }

    /// All entries filed under one index key.
    private func read(_ dict: Loaded, _ key: String) throws -> [Entry] {
        var entries: [Entry] = []
        if key.isEmpty { return entries }
        let target = Array(key.utf8)

        // The last signpost that sorts before the key: its stretch of the index is where the key's lines begin.
        var lo = 0, hi = dict.signKeys.count - 1, sign = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if dict.signKeys[mid].lexicographicallyPrecedes(target) {
                sign = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }

        let handle = try FileHandle(forReadingFrom: dict.indexURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(sign < 0 ? 0 : dict.signPos[sign]))
        var reader = LineReader(handle: handle)
        while let line = try reader.next() {
            let parts = line.split(separator: 9, omittingEmptySubsequences: false)
            if parts.count != 3 { continue }
            let k = Array(parts[0])
            if k.lexicographicallyPrecedes(target) { continue }
            if k != target { break }
            guard let offset = Int(String(decoding: parts[1], as: UTF8.self)),
                  let length = Int(String(decoding: parts[2], as: UTF8.self)) else { throw DictionaryError.damaged("The dictionary index is damaged.") }
            if length <= 0 || length > 200_000 { continue }
            let entry = Self.parse(String(decoding: try Self.readData(dict, offset: offset, length: length), as: UTF8.self))
            entry.order = offset
            entries.append(entry)
            if entries.count >= 40 { break }
        }
        return entries
    }

    private struct LineReader {
        let handle: FileHandle
        var buffer: [UInt8] = []
        var position = 0
        var done = false

        init(handle: FileHandle) { self.handle = handle }

        mutating func next() throws -> ArraySlice<UInt8>? {
            while true {
                if let newline = buffer[position...].firstIndex(of: 10) {
                    let line = buffer[position..<newline]
                    position = newline + 1
                    return line
                }
                if done {
                    if position >= buffer.count { return nil }
                    let line = buffer[position...]
                    position = buffer.count
                    return line
                }
                buffer.removeFirst(position)
                position = 0
                let more = try handle.read(upToCount: 65536) ?? Data()
                if more.isEmpty { done = true } else { buffer.append(contentsOf: more) }
            }
        }
    }

    /// dictzip is a gzip file cut into chunks that can each be unpacked alone, with a table of chunk sizes in the
    /// header. That is what lets one entry be read without unpacking the other hundred megabytes.
    static func readDictzipHeader(_ url: URL) throws -> (chunkLength: Int, chunkStart: [Int]) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let b = [UInt8](try handle.read(upToCount: 1 << 20) ?? Data())
        var p = 0
        let notDictzip = DictionaryError.damaged("Not a dictzip file.")
        func byte() throws -> Int {
            guard p < b.count else { throw notDictzip }
            p += 1
            return Int(b[p - 1])
        }
        func u16() throws -> Int { try byte() | (try byte() << 8) }

        guard try byte() == 0x1F, try byte() == 0x8B else { throw DictionaryError.damaged("Not a gzip file.") }
        _ = try byte()
        let flags = try byte()
        p += 6
        guard flags & 4 != 0 else { throw notDictzip }

        let extraLength = try u16()
        let extraEnd = p + extraLength
        var chunkLength = 0
        var sizes: [Int]?
        while p + 4 <= extraEnd {
            let id1 = try byte(), id2 = try byte()
            let length = try u16()
            let next = p + length
            if id1 == 0x52 && id2 == 0x41 { // "RA"
                _ = try u16() // version
                chunkLength = try u16()
                let count = try u16()
                sizes = try (0..<count).map { _ in try u16() }
            }
            p = next
        }
        guard let sizes, chunkLength > 0 else { throw notDictzip }

        p = extraEnd
        if flags & 8 != 0 { while try byte() != 0 {} }   // original file name
        if flags & 16 != 0 { while try byte() != 0 {} }  // comment
        if flags & 2 != 0 { p += 2 }                     // header checksum

        var starts = [p]
        for size in sizes { starts.append(starts.last! + size) }
        return (chunkLength, starts)
    }

    private static func readData(_ dict: Loaded, offset: Int, length: Int) throws -> Data {
        let cl = dict.chunkLength
        let first = offset / cl, last = (offset + length - 1) / cl
        if last >= dict.chunkStart.count - 1 { throw DictionaryError.damaged("The dictionary index points past its data.") }

        let handle = try FileHandle(forReadingFrom: dict.dataURL)
        defer { try? handle.close() }
        var result = Data(capacity: length)
        for chunk in first...last {
            try handle.seek(toOffset: UInt64(dict.chunkStart[chunk]))
            let packed = try handle.read(upToCount: dict.chunkStart[chunk + 1] - dict.chunkStart[chunk]) ?? Data()
            let from = chunk == first ? offset % cl : 0
            let to = chunk == last ? (offset + length - 1) % cl + 1 : cl
            let plain = try inflateRaw(packed, upTo: to)
            if plain.count < to { throw DictionaryError.damaged("A dictionary chunk is shorter than its index says.") }
            result.append(contentsOf: plain[from..<to])
        }
        return result
    }

    /// Unpacks the first `upTo` bytes of one dictzip chunk: raw deflate data that ends in a flush, not an end marker.
    static func inflateRaw(_ packed: Data, upTo: Int) throws -> [UInt8] {
        var stream = z_stream()
        guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw DictionaryError.damaged("Couldn't start unpacking the dictionary.")
        }
        defer { inflateEnd(&stream) }
        var input = [UInt8](packed)
        var output = [UInt8](repeating: 0, count: max(upTo, 1))
        let status: Int32 = input.withUnsafeMutableBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                stream.next_in = inp.baseAddress
                stream.avail_in = uInt(inp.count)
                stream.next_out = out.baseAddress
                stream.avail_out = uInt(out.count)
                return inflate(&stream, Z_SYNC_FLUSH)
            }
        }
        if status != Z_OK && status != Z_STREAM_END && status != Z_BUF_ERROR {
            throw DictionaryError.damaged("A dictionary chunk is damaged.")
        }
        return Array(output[0..<(output.count - Int(stream.avail_out))])
    }

    // ───────────────────────── Understanding an entry ─────────────────────────

    private static let headLine = try! NSRegularExpression(pattern: #"^(?<word>.+?)(?:\s+/[^/]*/)?(?:\s+<(?<tags>[^>]*)>)?\s*$"#)
    private static let numbered = try! NSRegularExpression(pattern: #"^\d+\.\s+(?<text>.*?)(?:\s*\d+\.)?$"#)
    private static let dated = try! NSRegularExpression(pattern: #"\[(obs|archaic|dated|rare|poet|slang|vulg|coll)\.?\]"#)
    private static let braces = try! NSRegularExpression(pattern: #"\{([^}]*)\}"#)
    private static let markup = try! NSRegularExpression(pattern: #"<[^>]*>|(?<=^|\s)/[^/\s][^/]*/(?=$|[\s,])"#)
    private static let spaces = try! NSRegularExpression(pattern: #"\s+"#)

    private static func replace(_ regex: NSRegularExpression, in s: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    private static func firstMatch(_ regex: NSRegularExpression, _ s: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
    }

    private static func group(_ m: NSTextCheckingResult, _ name: String, in s: String) -> String {
        guard let r = Range(m.range(withName: name), in: s) else { return "" }
        return String(s[r])
    }

    /// Entries are plain text. The first line is the word, its pronunciation and grammar ("Berghang /…/ <masc, n, sg>");
    /// then come the translations, quoted examples, synonyms and cross-references.
    static func parse(_ text: String) -> Entry {
        let entry = Entry()
        let lines = text.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        guard let firstLine = lines.first else { return entry }

        let headText = firstLine.trimmingCharacters(in: .whitespaces)
        let head = firstMatch(headLine, headText)
        entry.headword = head.map { group($0, "word", in: headText).trimmingCharacters(in: .whitespaces) } ?? headText
        let tags = head.map { group($0, "tags", in: headText) } ?? ""
        for tag in tags.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !tag.isEmpty {
            switch tag {
            case "masc": entry.gender = "der"
            case "fem": entry.gender = "die"
            case "neut": entry.gender = "das"
            case "pl": entry.plural = true
            case "intr": entry.intransitive = true
            case "n": entry.pos = "noun"
            case "v", "vt", "vi", "vr": entry.pos = "verb"
            case "adj": entry.pos = "adjective"
            case "adv": entry.pos = "adverb"
            case "prep": entry.pos = "preposition"
            case "conj": entry.pos = "conjunction"
            case "pron": entry.pos = "pronoun"
            case "num": entry.pos = "numeral"
            case "interj", "int": entry.pos = "interjection"
            default: break
            }
        }
        if entry.pos.isEmpty && (entry.plural || !entry.gender.isEmpty) { entry.pos = "noun" }

        let body = lines.dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let isNumbered = body.contains { firstMatch(numbered, $0) != nil } // dictionaries built from Wiktionary number their senses
        for line in body {
            if line.hasPrefix("\"") { entry.examples += 1; continue }
            let lower = line.lowercased()
            if lower.hasPrefix("see:") {
                let ns = line as NSString
                entry.references += braces.matches(in: line, range: NSRange(location: 0, length: ns.length))
                    .map { ns.substring(with: $0.range(at: 1)).trimmingCharacters(in: .whitespaces) }
                continue
            }
            if lower.hasPrefix("synonym") || lower.hasPrefix("note:") || lower.hasPrefix("antonym") { continue }

            var content = line
            if isNumbered {
                guard let m = firstMatch(numbered, line) else { continue } // a definition in the source language, not a translation
                content = group(m, "text", in: line)
            }
            if entry.terms.isEmpty && (content.hasPrefix("[") || firstMatch(dated, content) != nil) { entry.labelled = true }

            content = replace(spaces, in: replace(markup, in: content, with: " "), with: " ")
                .replacingOccurrences(of: " ,", with: ",").trimmingCharacters(in: .whitespaces)
            for raw in content.components(separatedBy: ", ") {
                let term = raw.trimmingCharacters(in: .whitespaces)
                if !term.isEmpty && term.contains(where: \.isLetter) && !entry.terms.contains(term) {
                    entry.terms.append(String(term.reversed().drop(while: { $0 == "," }).reversed()))
                }
            }
        }
        return entry
    }

    // ───────────────────────── Downloading and installing ─────────────────────────

    /// Downloads the dictionary for a language pair from FreeDict and installs it. Throws if there is none.
    public func install(_ source: String, _ target: String, progress: @escaping @Sendable (String) -> Void) async throws {
        guard let pair = Self.pairFor(source, target), let root else { throw DictionaryError.noDictionary }
        progress("Looking the dictionary up at FreeDict…")

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        config.httpAdditionalHeaders = ["User-Agent": "Wortfang/1.0 (language-learning overlay)"]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var url: URL?, checksum: String?, edition = "", size = 0, headwords = 0
        let (database, _) = try await session.data(from: Self.databaseURL)
        for item in (try JSONSerialization.jsonObject(with: database) as? [[String: Any]]) ?? [] where item["name"] as? String == pair {
            edition = item["edition"] as? String ?? ""
            headwords = item["headwords"].flatMap { Int("\($0)") } ?? 0
            for release in item["releases"] as? [[String: Any]] ?? [] where release["platform"] as? String == "dictd" {
                url = (release["URL"] as? String).flatMap(URL.init(string:))
                checksum = release["checksum"] as? String
                size = release["size"].flatMap { Int("\($0)") } ?? 0
            }
        }
        guard let url, url.absoluteString.hasPrefix("https://download.freedict.org/") else { throw DictionaryError.noDictionary }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let archive = root.appendingPathComponent(pair + ".download")
        defer { try? FileManager.default.removeItem(at: archive) }

        let (bytes, response) = try await session.bytes(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw URLError(.badServerResponse) }
        let total = response.expectedContentLength > 0 ? Int(response.expectedContentLength) : size
        FileManager.default.createFile(atPath: archive.path, contents: nil)
        let out = try FileHandle(forWritingTo: archive)
        var buffer = [UInt8]()
        buffer.reserveCapacity(1 << 16)
        var done = 0, lastPercent = -1
        do {
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count < 1 << 16 { continue }
                try out.write(contentsOf: buffer)
                done += buffer.count
                buffer.removeAll(keepingCapacity: true)
                try Task.checkCancellation()
                let percent = total > 0 ? done * 100 / total : 0
                if percent != lastPercent {
                    lastPercent = percent
                    progress(total > 0
                        ? String(format: "Downloading %.1f MB… %d%%", Double(total) / 1_048_576, percent)
                        : String(format: "Downloading… %.1f MB", Double(done) / 1_048_576))
                }
            }
            try out.write(contentsOf: buffer)
            try out.close()
        } catch {
            try? out.close()
            throw error
        }

        if let checksum, checksum.count == 128 {
            progress("Checking the download…")
            if try Self.sha512(archive).caseInsensitiveCompare(checksum) != .orderedSame { throw DictionaryError.damagedDownload }
        }
        try Task.checkCancellation()
        try installFromArchive(archive, pair: pair, edition: edition, headwords: headwords, progress: progress)
    }

    private static func sha512(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA512()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Unpacks a FreeDict "dictd" archive (.tar.xz) and builds the index Wortfang reads.
    public func installFromArchive(_ archive: URL, pair: String, edition: String, headwords: Int, progress: (String) -> Void) throws {
        guard let root else { throw DictionaryError.noDictionary }
        let fm = FileManager.default
        let work = root.appendingPathComponent(pair + ".installing", isDirectory: true)
        let final = root.appendingPathComponent(pair, isDirectory: true)
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        progress("Unpacking…")
        // tar refuses names that climb out of the folder; the files are then picked by name, so nothing in the
        // archive decides where a file of ours is written.
        let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xf", archive.path, "-C", unpacked.path]
        tar.standardOutput = FileHandle.nullDevice
        tar.standardError = FileHandle.nullDevice
        try tar.run()
        tar.waitUntilExit()
        if tar.terminationStatus != 0 { throw DictionaryError.unexpectedFormat }

        var haveIndex = false, haveData = false
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        for case let file as URL in fm.enumerator(at: unpacked, includingPropertiesForKeys: keys) ?? FileManager.DirectoryEnumerator() {
            let values = try file.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let name = file.lastPathComponent
            let saveAs: String? = name.lowercased().hasSuffix(".index") ? "raw.index"
                : name.lowercased().hasSuffix(".dict.dz") ? "dict.dz"
                : ["COPYING", "LICENSE", "AUTHORS", "README"].contains(name) ? name + ".txt"
                : nil
            guard let saveAs else { continue }
            let to = work.appendingPathComponent(saveAs)
            try? fm.removeItem(at: to)
            try fm.moveItem(at: file, to: to)
            haveIndex = haveIndex || saveAs == "raw.index"
            haveData = haveData || saveAs == "dict.dz"
        }
        try? fm.removeItem(at: unpacked)
        if !haveIndex || !haveData { throw DictionaryError.unexpectedFormat }
        _ = try Self.readDictzipHeader(work.appendingPathComponent("dict.dz")) // fail now, not at the first lookup

        progress("Building the index…")
        let rawIndex = work.appendingPathComponent("raw.index")
        let raw = String(decoding: try Data(contentsOf: rawIndex), as: UTF8.self)
        var lines: [(key: [UInt8], offset: Int, length: Int)] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.count < 3 { continue }
            let key = Self.norm(String(parts[0]))
            if key.isEmpty || key.hasPrefix("00database") { continue }
            lines.append((Array(key.utf8), try Self.base64Number(String(parts[1])), try Self.base64Number(String(parts[2]))))
        }
        lines.sort { a, b in a.key == b.key ? a.offset < b.offset : a.key.lexicographicallyPrecedes(b.key) }
        var index = Data()
        index.reserveCapacity(lines.count * 32)
        for line in lines {
            index.append(contentsOf: line.key)
            index.append(contentsOf: Array("\t\(line.offset)\t\(line.length)\n".utf8))
        }
        try index.write(to: work.appendingPathComponent("index.tsv"))
        try fm.removeItem(at: rawIndex)

        var count = headwords
        if count <= 0 {
            var seen = Set<[UInt8]>()
            for line in lines { seen.insert(line.key) }
            count = seen.count
        }
        try Json.write(DictionaryInfo(pair: pair, edition: edition, headwords: count), to: work.appendingPathComponent("info.json"))

        gate.lock()
        defer { gate.unlock() }
        loaded.removeValue(forKey: pair)
        try? fm.removeItem(at: final)
        try fm.moveItem(at: work, to: final)
    }

    /// The dictd index writes numbers in base 64, most significant digit first.
    static func base64Number(_ digits: String) throws -> Int {
        var value = 0
        for c in digits.trimmingCharacters(in: .whitespaces).unicodeScalars {
            let digit: Int
            switch c.value {
            case 65...90: digit = Int(c.value) - 65        // A-Z
            case 97...122: digit = Int(c.value) - 97 + 26  // a-z
            case 48...57: digit = Int(c.value) - 48 + 52   // 0-9
            case 43: digit = 62                            // +
            case 47: digit = 63                            // /
            default: throw DictionaryError.damaged("Unexpected character in the dictionary index.")
            }
            value = value * 64 + digit
        }
        return value
    }

    public func remove(_ source: String, _ target: String) throws {
        guard let pair = Self.pairFor(source, target), let root else { return }
        gate.lock()
        defer { gate.unlock() }
        loaded.removeValue(forKey: pair)
        let dir = root.appendingPathComponent(pair, isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }
}

/// Guesses at the dictionary form of an inflected word, for dictionaries that list only that form.
public enum WordForms {
    private static let germanEndings = ["en", "em", "er", "es", "e", "n", "s", "ere", "eren", "erer", "eres", "ste", "sten", "ster", "stes"]
    private static let germanVerbEndings = ["t", "et", "st", "est", "te", "ten", "tet", "test", "e"]

    /// Forms to try, likeliest first. They are guesses; only one that the dictionary really lists is used.
    public static func candidates(_ word: String, _ language: String) -> [String] {
        let all: [String] = switch language {
        case "de": german(word)
        case "en": english(word)
        default: []
        }
        var seen: Set<String> = [word]
        return all.filter { $0.count >= 3 && seen.insert($0).inserted }
    }

    private static func german(_ w: String) -> [String] {
        var out: [String] = []
        // "ordentliche" → "ordentlich", "Räubers" → "Räuber"
        for ending in germanEndings where w.hasSuffix(ending) { out.append(String(w.dropLast(ending.count))) }
        // "schuldet" → "schulden", "nennst" → "nennen"
        for ending in germanVerbEndings where w.hasSuffix(ending) {
            let stem = String(w.dropLast(ending.count))
            out.append(stem + "en")
            out.append(stem + "n")
        }
        // "gemacht" → "machen"
        if w.hasPrefix("ge") && w.hasSuffix("t") && w.count > 5 { out.append(String(w.dropFirst(2).dropLast()) + "en") }
        return out
    }

    private static func english(_ w: String) -> [String] {
        var out: [String] = []
        if w.hasSuffix("ies") { out.append(String(w.dropLast(3)) + "y") }
        for ending in ["es", "s", "ed", "ing", "d"] where w.hasSuffix(ending) {
            out.append(String(w.dropLast(ending.count)))
            if ending == "ed" || ending == "ing" { out.append(String(w.dropLast(ending.count)) + "e") }
        }
        return out
    }
}
