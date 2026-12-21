import Foundation
import XCTest
import zlib
@testable import WortfangCore

/// Builds a small FreeDict-style dictionary (dictd index plus dictzip data, packed as .tar.xz), installs it and looks
/// words up. Chunks are tiny, so entries straddle chunk borders the way they do in the real download.
final class OfflineDictionaryTests: XCTestCase {
    private static let entries: [(head: String, body: String)] = [
        ("Räuber", "Räuber /ˈʁɔɪ̯bɐ/ <masc, n, sg>\nrobber, bandit\n      \"Die Räuber kamen nachts.\"  - The robbers came at night.\n see: {Räubern}\n"),
        ("Straße", "Straße /ʃtʁaːsə/ <fem, n, sg>\nstreet, road\n"),
        ("Straßen", "Straßen /ʃtʁaːsən/ <pl>\nstreets, roads\n see: {Straße}\n"),
        ("jdm. etw. schulden", "jdm. etw. schulden <vt>\nowe sb. sth., owe sth. to sb.\n"),
        ("ging", "ging\nwalked, went\n see: {gehen}, {geht}\n"),
        ("Gefallen", "Gefallen <masc, n, sg>\nfavour [Br.], favor [Am.]\n"),
        ("Gefallen", "Gefallen <neut, n, sg>\npleasure\n"),
        ("Gefallen", "Gefallen <masc, n, sg>\nkindness\n"),
        ("Gefallen", "Gefallen <neut, n, sg>\nenjoyment\n"),
    ]

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wortfang-dict-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func installed() throws -> OfflineDictionary {
        var text = Data()
        var index = "00databaseinfo\tA\tB\n"
        for e in Self.entries {
            let body = Data(e.body.utf8)
            index += "\(e.head)\t\(b64(text.count))\t\(b64(body.count))\n"
            text.append(body)
        }
        let stage = root.appendingPathComponent("stage/deu-eng", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data(index.utf8).write(to: stage.appendingPathComponent("deu-eng.index"))
        try dictzip(text, chunk: 48).write(to: stage.appendingPathComponent("deu-eng.dict.dz"))
        try Data("test licence".utf8).write(to: stage.appendingPathComponent("COPYING"))

        let archive = root.appendingPathComponent("deu-eng.dictd.tar.xz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cJf", archive.path, "-C", root.appendingPathComponent("stage").path, "deu-eng"]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)

        let dict = OfflineDictionary(root: root.appendingPathComponent("dictionaries"))
        try dict.installFromArchive(archive, pair: "deu-eng", edition: "test", headwords: 0) { _ in }
        return dict
    }

    func testInstallAndLookUp() throws {
        let dict = try installed()
        let info = try XCTUnwrap(dict.installed("de", "en"))
        XCTAssertEqual(info.edition, "test")
        XCTAssertEqual(info.headwords, 6) // distinct index keys, without the 00database line
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("dictionaries/deu-eng/COPYING.txt").path))
        XCTAssertNil(dict.installed("de", "fr"))

        let robber = try XCTUnwrap(dict.lookup("Räuber", source: "de", target: "en"))
        XCTAssertEqual(robber.text, "robber, bandit")
        XCTAssertTrue(robber.offline)
        XCTAssertEqual(robber.dict, [DictGroup(pos: "noun", terms: ["robber", "bandit"])])
        XCTAssertEqual(dict.article("Räuber", source: "de", target: "en"), ArticleInfo(article: "der", baseForm: nil))

        // A plural takes its article from the singular it refers to.
        XCTAssertEqual(dict.article("Straßen", source: "de", target: "en"), ArticleInfo(article: "die", baseForm: "Straße"))
        XCTAssertEqual(dict.lookup("Straßen", source: "de", target: "en")?.baseForm, "Straße")

        // Two genders only when several entries agree on the second.
        XCTAssertEqual(dict.article("Gefallen", source: "de", target: "en")?.article, "der/das")

        // An inflected verb finds its infinitive, filed with its objects.
        let owes = try XCTUnwrap(dict.lookup("schuldet", source: "de", target: "en"))
        XCTAssertEqual(owes.baseForm, "schulden")
        XCTAssertEqual(owes.text, "owe sb. sth., owe sth. to sb.")

        // A bare verb form names its infinitive among its cross-references.
        XCTAssertEqual(dict.lookup("ging", source: "de", target: "en")?.baseForm, "gehen")

        XCTAssertNil(dict.lookup("Unbekanntes", source: "de", target: "en"))

        try dict.remove("de", "en")
        XCTAssertNil(dict.installed("de", "en"))
        XCTAssertNil(dict.lookup("Räuber", source: "de", target: "en"))
    }

    func testTranslatorFallsBackToTheDictionaryOffline() async throws {
        _ = try installed()
        Translator.forceOffline = true
        defer { Translator.forceOffline = false }
        let translator = Translator(cacheURL: nil, dictionaryRoot: root.appendingPathComponent("dictionaries")) { ("de", "en") }
        let r = try await translator.translateWord("Räuber")
        XCTAssertEqual(r.text, "robber, bandit")
        XCTAssertTrue(r.offline)
        let article = await translator.article("Straßen")
        XCTAssertEqual(article, ArticleInfo(article: "die", baseForm: "Straße"))
        do {
            _ = try await translator.translate("Ein ganzer Satz, den kein Wörterbuch kennt.")
            XCTFail("a sentence has no offline answer")
        } catch {}
    }

    func testEntryParsing() {
        let e = OfflineDictionary.parse("Berghang /bɛɾkhaŋ/ <masc, n, sg>\n[geogr.] slope, hillside\n \"am Berghang\" - on the slope\n see: {Hang}, {Berghänge}\n   Synonym: {Hang}\n")
        XCTAssertEqual(e.headword, "Berghang")
        XCTAssertEqual(e.gender, "der")
        XCTAssertEqual(e.pos, "noun")
        XCTAssertTrue(e.labelled)
        XCTAssertEqual(e.terms, ["[geogr.] slope", "hillside"])
        XCTAssertEqual(e.examples, 1)
        XCTAssertEqual(e.references, ["Hang", "Berghänge"])

        // Dictionaries built from Wiktionary number their senses and define the word in its own language too.
        let w = OfflineDictionary.parse("Haus <neut, n>\nGebäude zum Wohnen\n1. house, building\n2. home 2.\n")
        XCTAssertEqual(w.terms, ["house", "building", "home"])
    }

    func testBase64NumbersAndNorm() throws {
        XCTAssertEqual(try OfflineDictionary.base64Number("A"), 0)
        XCTAssertEqual(try OfflineDictionary.base64Number("BA"), 64)
        XCTAssertEqual(try OfflineDictionary.base64Number("/"), 63)
        XCTAssertThrowsError(try OfflineDictionary.base64Number("a-b"))
        XCTAssertEqual(OfflineDictionary.norm("  jdm. etw.  Schulden! "), "jdm etw schulden")
    }

    func testWordForms() {
        XCTAssertTrue(WordForms.candidates("ordentliche", "de").contains("ordentlich"))
        XCTAssertTrue(WordForms.candidates("schuldet", "de").contains("schulden"))
        XCTAssertTrue(WordForms.candidates("gemacht", "de").contains("machen"))
        XCTAssertEqual(WordForms.candidates("elegies", "en").first, "elegy")
        XCTAssertFalse(WordForms.candidates("gehen", "de").contains("gehen"))
        XCTAssertTrue(WordForms.candidates("ciao", "it").isEmpty)
    }

    func testPairs() {
        XCTAssertEqual(OfflineDictionary.pairFor("de", "en"), "deu-eng")
        XCTAssertEqual(OfflineDictionary.pairFor("de", "zh-CN"), "deu-zho")
        XCTAssertNil(OfflineDictionary.pairFor("de", "xx"))
    }

    // ───────────────────────── Building test files ─────────────────────────

    private func b64(_ n: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        var n = n, out = ""
        repeat {
            out = String(alphabet[n % 64]) + out
            n /= 64
        } while n > 0
        return out
    }

    /// A gzip file in chunks that unpack alone, with the chunk table in the header, as dictzip writes it.
    private func dictzip(_ text: Data, chunk: Int) throws -> Data {
        var stream = z_stream()
        XCTAssertEqual(deflateInit2_(&stream, 9, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)), Z_OK)
        defer { deflateEnd(&stream) }
        var chunks: [[UInt8]] = []
        let bytes = [UInt8](text)
        for start in stride(from: 0, to: bytes.count, by: chunk) {
            var input = Array(bytes[start..<min(start + chunk, bytes.count)])
            var output = [UInt8](repeating: 0, count: input.count * 2 + 64)
            input.withUnsafeMutableBufferPointer { i in
                output.withUnsafeMutableBufferPointer { o in
                    stream.next_in = i.baseAddress
                    stream.avail_in = uInt(i.count)
                    stream.next_out = o.baseAddress
                    stream.avail_out = uInt(o.count)
                    _ = deflate(&stream, Z_FULL_FLUSH)
                }
            }
            chunks.append(Array(output[0..<(output.count - Int(stream.avail_out))]))
        }

        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        let field = u16(1) + u16(chunk) + u16(chunks.count) + chunks.flatMap { u16($0.count) }
        let extra = [0x52, 0x41] + u16(field.count) + field // "RA"
        var out: [UInt8] = [0x1F, 0x8B, 8, 4, 0, 0, 0, 0, 0, 3]
        out += u16(extra.count) + extra
        for c in chunks { out += c }
        return Data(out)
    }
}

final class DefinitionTests: XCTestCase {
    func testPiecesOfATranslation() {
        let pieces = Definable.pieces("favour [Br.], station house")
        XCTAssertEqual(pieces.filter(\.isWord).map(\.text), ["favour", "station", "house"])
        XCTAssertEqual(pieces.map(\.text).joined(), "favour [Br.], station house")
        XCTAssertNil(pieces.first { $0.text == "station" }?.phrase) // four words with the label's gap: too long to try whole
        XCTAssertEqual(Definable.pieces("station house").first?.phrase, "station house")

        // Placeholders and single letters are not looked up; a two-word phrase is tried whole.
        let owe = Definable.pieces("owe sb. sth.")
        XCTAssertEqual(owe.filter(\.isWord).map(\.text), ["owe"])
        XCTAssertEqual(Definable.pieces("an elegy").first { $0.text == "elegy" }?.phrase, "an elegy")
        XCTAssertNil(Definable.pieces("elegy").first?.phrase)
    }

    func testDefinitionsFromWiktionary() throws {
        let json = #"""
        {"en":[{"partOfSpeech":"Noun","language":"English","definitions":[
            {"definition":"A <a href=\"/wiki/mournful\">mournful</a> or plaintive poem; a funeral song.<style>.x{}</style>"},
            {"definition":"<span class=\"defdate\">From 16th c.</span> A poem written in &quot;elegiac&quot; couplets."},
            {"definition":"Any lament."},
            {"definition":"A fourth one, which is left out."}]},
          {"partOfSpeech":"Verb","definitions":[{"definition":"To lament."}]}],
         "de":[{"partOfSpeech":"Noun","definitions":[{"definition":"Elegie"}]}]}
        """#
        let r = Translator.parseDefinitions(Data(json.utf8))
        XCTAssertNil(r.baseForm)
        XCTAssertEqual(r.groups.map(\.pos), ["noun", "verb"])
        XCTAssertEqual(r.groups[0].terms, ["A mournful or plaintive poem; a funeral song.", "A poem written in \"elegiac\" couplets.", "Any lament."])

        let plural = #"""
        {"en":[{"partOfSpeech":"Noun","definitions":[{"definition":"<span class=\"form-of-definition use-with-mention\">plural of <span class=\"form-of-definition-link\"><i><a href=\"/wiki/elegy#English\" title=\"elegy\">elegy</a></i></span></span>"}]}]}
        """#
        let p = Translator.parseDefinitions(Data(plural.utf8))
        XCTAssertEqual(p.baseForm, "elegy")
        XCTAssertEqual(p.note, "plural of elegy")
        XCTAssertTrue(p.groups.isEmpty)
    }

    func testHtmlDecode() {
        XCTAssertEqual(Translator.htmlDecode("caf&#233; &amp; t&#xE9;a &lt;3 &unknown;"), "café & téa <3 &unknown;")
    }

    func testMyMemory() {
        let ok = #"{"responseData":{"translatedText":" robber ","match":0.99},"responseStatus":200}"#
        XCTAssertEqual(Translator.parseMyMemory(Data(ok.utf8))?.text, "robber")
        let refused = #"{"responseData":{"translatedText":"MYMEMORY WARNING: YOU USED ALL AVAILABLE FREE TRANSLATIONS"},"responseStatus":"429"}"#
        XCTAssertNil(Translator.parseMyMemory(Data(refused.utf8)))
    }

    func testMouseHotkeySettingIsKept() throws {
        let json = #"{"MacHotkeyMouseButton": 3, "MacHotkeyModifiers": 2048, "HotkeyVk": 5}"#
        let s = try Json.decoder.decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.macHotkeyMouseButton, 3)
        XCTAssertEqual(AppSettings().macHotkeyMouseButton, 0)
    }
}
