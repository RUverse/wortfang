import Foundation

/// Splits a piece of translation into the words a click can explain ("elegy") and what sits between them, for the
/// times when the translation is itself a word you don't know. A port of AddDefinable in OverlayWindow.xaml.cs.
public enum Definable {
    public struct Piece: Equatable {
        public let text: String
        /// A word worth looking up: not a label such as "[Br.]", a placeholder such as "sb." or a single letter.
        public let isWord: Bool
        /// A short phrase to try whole first ("station house"), then the word itself.
        public let phrase: String?

        public init(text: String, isWord: Bool, phrase: String? = nil) {
            self.text = text
            self.isWord = isWord
            self.phrase = phrase
        }
    }

    private static let pieceRegex = try! NSRegularExpression(pattern: #"\[[^\]]*\]|[\p{L}][\p{L}\p{M}'’-]*|[^\p{L}\[]+|\["#)
    private static let labels = try! NSRegularExpression(pattern: #"\[[^\]]*\]"#)
    private static let spaces = try! NSRegularExpression(pattern: #"\s+"#)

    public static func pieces(_ term: String) -> [Piece] {
        let ns = term as NSString
        let all = NSRange(location: 0, length: ns.length)
        // Labels such as "[Br.]" and placeholders such as "sb." are not words to look up.
        let unlabelled = labels.stringByReplacingMatches(in: term, range: all, withTemplate: " ")
        let phrase = spaces.stringByReplacingMatches(in: unlabelled, range: NSRange(location: 0, length: (unlabelled as NSString).length), withTemplate: " ")
            .trimmingCharacters(in: .whitespaces)
        let words = phrase.filter { $0 == " " }.count + 1

        return pieceRegex.matches(in: term, range: all).map { m in
            let value = ns.substring(with: m.range)
            let end = m.range.location + m.range.length
            let dotAfter = end < ns.length && ns.character(at: end) == 0x2E // "."
            let word = value.first!.isLetter && value.count > 1 && !value.hasSuffix(".") && !(dotAfter && value.count <= 3)
            let whole = word && (words == 2 || words == 3) && phrase != value ? phrase : nil
            return Piece(text: value, isWord: word, phrase: whole)
        }
    }
}
