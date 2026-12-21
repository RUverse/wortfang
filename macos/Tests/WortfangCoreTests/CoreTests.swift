import CoreGraphics
import Foundation
import XCTest
@testable import WortfangCore

/// Lays words out on a line the way text recognition reports them: left to right, fixed height.
private func line(_ text: String, x: Double = 100, y: Double, height: Double = 30, charWidth: Double = 15) -> OcrLine {
    var words: [OcrWord] = []
    var left = x
    for w in text.split(separator: " ") {
        let width = Double(w.count) * charWidth
        words.append(OcrWord(String(w), CGRect(x: left, y: y, width: width, height: height)))
        left += width + charWidth
    }
    return OcrLine(words)
}

final class ScreenTextTests: XCTestCase {
    func testCleanWordStripsPunctuationAndQuotes() {
        XCTAssertEqual(ScreenText.cleanWord("„Händler,“"), "Händler")
        XCTAssertEqual(ScreenText.cleanWord("(3.)"), "3")
        XCTAssertEqual(ScreenText.cleanWord("…"), "")
    }

    func testLinesBelowEachOtherFormOneParagraph() {
        let text = ScreenText.build([
            line("Nimm dieses Schwert, Fremder. Die Straßen", y: 100),
            line("sind gefährlich geworden.", y: 140),
            line("Gesundheit 84 / 100", x: 1500, y: 600),
        ])
        XCTAssertEqual(text.paragraphs.count, 2)
        XCTAssertEqual(text.join(para: 0, 0, text.paragraphs[0].tokens.count - 1),
                       "Nimm dieses Schwert, Fremder. Die Straßen sind gefährlich geworden.")
    }

    func testHyphenatedWordIsJoinedAcrossLines() {
        let text = ScreenText.build([
            line("wird dir eine or-", y: 100),
            line("dentliche Rüstung schmieden.", y: 140),
        ])
        let tokens = text.paragraphs[0].tokens
        XCTAssertEqual(tokens.map(\.clean), ["wird", "dir", "eine", "ordentliche", "Rüstung", "schmieden"])
        XCTAssertEqual(tokens[3].words.count, 2)
    }

    func testSentenceRangeStopsAtFullStopsButNotAbbreviationsOrOrdinals() {
        let text = ScreenText.build([line("Das ist z.B. gut. Am 3. Tag kommt er zurück! Dann geht es weiter.", y: 100)])
        let tokens = text.paragraphs[0].tokens
        let tag = tokens.firstIndex { $0.clean == "Tag" }!
        let (a, b) = text.sentenceRange(para: 0, from: tag, to: tag)
        XCTAssertEqual(text.join(para: 0, a, b), "Am 3. Tag kommt er zurück!")
        let gut = tokens.firstIndex { $0.clean == "gut" }!
        let r = text.sentenceRange(para: 0, from: gut, to: gut)
        XCTAssertEqual(text.join(para: 0, r.a, r.b), "Das ist z.B. gut.")
    }

    func testEllipsisFollowedByLowerCaseContinuesTheSentence() {
        let text = ScreenText.build([line("Ist das eine Art … nun ja, Witz? Nein.", y: 100)])
        let (a, b) = text.sentenceRange(para: 0, from: 0, to: 0)
        XCTAssertEqual(text.join(para: 0, a, b), "Ist das eine Art … nun ja, Witz?")
        let nein = text.paragraphs[0].tokens.count - 1
        let r = text.sentenceRange(para: 0, from: nein, to: nein)
        XCTAssertEqual(text.join(para: 0, r.a, r.b), "Nein.")
    }

    func testPiecesOfOneRowAreMergedAndLoneQuoteBecomesEllipsis() {
        let left = line("Jacke", x: 100, y: 100)
        let quote = OcrLine([OcrWord("„", CGRect(x: 190, y: 100, width: 15, height: 30))])
        let right = line("und unter", x: 230, y: 101)
        let text = ScreenText.build([left, right, quote])
        XCTAssertEqual(text.paragraphs.count, 1)
        XCTAssertEqual(text.join(para: 0, 0, text.paragraphs[0].tokens.count - 1), "Jacke … und unter")
    }
}

final class OcrMergeTests: XCTestCase {
    func testLaterPassesOnlyAddWordsWhereNothingWasFound() {
        let first = [line("Aktuelle Aufgabe", y: 100)]
        let second = [
            line("Aktuelle Aufgabe", y: 101),             // same place: dropped
            line("Belohnung l 250", x: 600, y: 300),   // new words; the speck "l" splits the run
        ]
        let merged = OcrMerge.merge([first, second])
        XCTAssertEqual(merged.map { $0.words.map(\.text) }, [["Aktuelle", "Aufgabe"], ["Belohnung"]])
    }
}

final class TranslatorTests: XCTestCase {
    func testParsesTranslationDictionaryAndBaseForm() throws {
        let json = #"""
        {"sentences":[{"trans":"roads ","orig":"Straßen"},{"trans":"south"}],
         "dict":[{"pos":"noun","terms":["road","street","way","lane","avenue","drive","route"],"base_form":"Straße"},
                 {"pos":"verb","terms":[]}]}
        """#
        let r = try Translator.parse(Data(json.utf8))
        XCTAssertEqual(r.text, "roads south")
        XCTAssertEqual(r.baseForm, "Straße")
        XCTAssertEqual(r.dict, [DictGroup(pos: "noun", terms: ["road", "street", "way", "lane", "avenue", "drive"])])
    }

    func testReadsGenderOnlyFromTheGermanEntry() {
        let page = """
        == Schwert ({{Sprache|Deutsch}}) ==
        {{Deutsch Substantiv Übersicht
        |Genus=n
        }}
        == Schwert ({{Sprache|Niederländisch}}) ==
        |Genus=m
        """
        XCTAssertEqual(Translator.gender(fromWikitext: page).article, "das")
    }

    func testFollowsInflectedFormToItsBaseForm() {
        let page = "== Straßen ({{Sprache|Deutsch}}) ==\n{{Grundformverweis Dekl|Straße}}\n"
        let r = Translator.gender(fromWikitext: page)
        XCTAssertEqual(r.article, "")
        XCTAssertEqual(r.baseForm, "Straße")
    }

    func testCapitalsHelpers() {
        XCTAssertTrue(Translator.isAllCaps("ANSTRENGEN"))
        XCTAssertFalse(Translator.isAllCaps("Anstrengen"))
        XCTAssertFalse(Translator.isAllCaps("A"))
        XCTAssertEqual(Translator.titleCase("VERSCHRÄNKUNG"), "Verschränkung")
    }
}

final class DataTests: XCTestCase {
    /// A word list as the Windows app writes it: byte order mark, PascalCase, .NET dates with 7 fraction digits.
    func testReadsTheWindowsWordList() throws {
        let json = "\u{FEFF}" + """
        [
          {
            "Word": "Räuber",
            "Article": "der",
            "BaseForm": null,
            "Translation": "robber",
            "Details": "noun: robber, bandit",
            "Context": "seit die Räuber das alte Kloster besetzt haben.",
            "ContextTranslation": "since the robbers occupied the old monastery.",
            "Source": "Self-test",
            "Lang": "de",
            "Added": "2026-12-01T18:04:05.1234567+01:00",
            "Right": 2,
            "Wrong": 1
          },
          { "Word": "räuber", "Translation": "duplicate" }
        ]
        """
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("wordlist.json")
        try Data(json.utf8).write(to: url)

        let store = VocabStore.load(from: url)
        XCTAssertEqual(store.items.count, 1)
        let e = store.items[0]
        XCTAssertEqual(e.articlePrefix + e.word, "der Räuber")
        XCTAssertEqual(e.right, 2)
        XCTAssertEqual(e.added.timeIntervalSince1970, 1_796_144_645.1234567, accuracy: 0.001)
        XCTAssertTrue(store.contains(" RÄUBER "))

        store.add(VocabEntry(word: "Schwert"))
        let again = VocabStore.load(from: url)
        XCTAssertEqual(again.items.map(\.word), ["Räuber", "Schwert"])
        XCTAssertEqual(again.items[0].added.timeIntervalSince1970, e.added.timeIntervalSince1970, accuracy: 0.001)
        let saved = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(saved.contains("\"Word\" : \"Räuber\""))

        XCTAssertEqual(store.exportTsv().split(separator: "\n").first,
                       "der Räuber\trobber\tseit die Räuber das alte Kloster besetzt haben.\tsince the robbers occupied the old monastery.")
    }

    func testSettingsKeepDefaultsForMissingFields() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try Data(#"{"SourceLang":"fr","HotkeyModifiers":1,"HotkeyVk":84}"#.utf8).write(to: url)
        let s = AppSettings.load(from: url)
        XCTAssertEqual(s.sourceLang, "fr")
        XCTAssertEqual(s.targetLang, "en")
        XCTAssertEqual(s.macHotkeyKeyCode, AppSettings.defaultHotkeyKeyCode)
        XCTAssertEqual(s.dim, 0.3)
    }

    func testDatesWithoutOffsetAreLocalTime() {
        let d = Json.parseDate("2026-12-01T18:04:05")!
        XCTAssertEqual(Json.formatDate(d).prefix(19), "2026-12-01T18:04:05")
    }
}
