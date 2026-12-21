import CoreGraphics

/// One recognised word and where it sits on the screenshot (pixels).
public final class WordBox {
    public var index = 0
    public var raw = ""
    public var px = CGRect.zero
    public var lineTop = 0.0, lineBottom = 0.0
    public var para = -1
    public var token = -1
}

/// A word as the reader means it: punctuation attached, line-break hyphenation undone.
public final class Token {
    public var text = ""
    public var clean = ""
    public var words: [Int] = []
    public var clickable: Bool { clean.contains(where: \.isLetter) }
    public var key: String { clean.lowercased() }

    init(text: String, words: [Int]) {
        self.text = text
        self.clean = ScreenText.cleanWord(text)
        self.words = words
    }
}

public final class Paragraph {
    public var tokens: [Token] = []
}

/// Turns raw OCR lines into paragraphs and sentences, so a clicked word comes with its context.
/// A port of ScreenText.cs in the Windows app; keep the two in step.
public final class ScreenText {
    public private(set) var words: [WordBox] = []
    public private(set) var paragraphs: [Paragraph] = []

    private static let abbreviations: Set<String> = Set([
        "z.B.", "bzw.", "usw.", "Dr.", "Nr.", "ca.", "St.", "evtl.", "ggf.", "d.h.", "u.a.", "Hr.", "Fr.", "Prof.", "inkl.", "max.", "min.", "Lv.", "Stk.",
    ].map { $0.lowercased() })

    public static func build(_ input: [OcrLine]) -> ScreenText {
        let lines = mergeRows(input.filter { !$0.words.isEmpty })
        let st = ScreenText()
        let lineRects = lines.map { boundsOf($0.words) }

        // Group lines that sit directly under each other into paragraphs.
        var paraLines: [[Int]] = []
        for i in lines.indices {
            var best = -1
            var bestGap = Double.greatestFiniteMagnitude
            for p in paraLines.indices {
                let last = lineRects[paraLines[p].last!]
                if !continues(last, lineRects[i]) { continue }
                let gap = abs(lineRects[i].minY - last.maxY)
                if gap < bestGap { bestGap = gap; best = p }
            }
            if best >= 0 { paraLines[best].append(i) } else { paraLines.append([i]) }
        }

        for pl in paraLines {
            let para = Paragraph()
            let paraIndex = st.paragraphs.count
            for li in pl {
                var firstInLine = true
                for w in lines[li].words {
                    let box = WordBox()
                    box.index = st.words.count
                    box.raw = w.text
                    box.px = w.rect
                    box.para = paraIndex
                    box.lineTop = lineRects[li].minY
                    box.lineBottom = lineRects[li].maxY
                    st.words.append(box)

                    let prev = para.tokens.last
                    let joinsHyphen: Bool = {
                        guard firstInLine, let prev, prev.text.count > 2, prev.text.hasSuffix("-"),
                              let first = w.text.first, first.isLowercase else { return false }
                        return prev.text.dropLast().last?.isLetter == true
                    }()
                    if joinsHyphen, let prev {
                        prev.text = String(prev.text.dropLast()) + w.text
                        prev.clean = cleanWord(prev.text)
                        prev.words.append(box.index)
                        box.token = para.tokens.count - 1
                    } else {
                        box.token = para.tokens.count
                        para.tokens.append(Token(text: w.text, words: [box.index]))
                    }
                    firstInLine = false
                }
            }
            st.paragraphs.append(para)
        }
        return st
    }

    private static func boundsOf(_ words: [OcrWord]) -> CGRect {
        words.dropFirst().reduce(words[0].rect) { $0.union($1.rect) }
    }

    /// Text recognition splits a row of text in two at a wide gap (an ellipsis, a dash, extra spacing). Pieces that sit
    /// side by side on the same row are one line to the reader, so join them before looking for paragraphs.
    static func mergeRows(_ lines: [OcrLine]) -> [OcrLine] {
        var rows: [[OcrWord]] = []
        var rects: [CGRect] = []
        for line in lines {
            let r = boundsOf(line.words)
            var target = -1
            for i in rows.indices where target < 0 {
                let o = rects[i]
                let small = min(o.height, r.height), big = max(o.height, r.height)
                let overlap = min(o.maxY, r.maxY) - max(o.minY, r.minY)
                let gap = max(r.minX - o.maxX, o.minX - r.maxX)
                if small / big > 0.5, overlap > 0.6 * small, gap < 2.5 * big { target = i }
            }
            if target < 0 {
                rows.append(line.words)
                rects.append(r)
            } else {
                rows[target].append(contentsOf: line.words)
                rects[target] = rects[target].union(r)
            }
        }
        // A lone opening quote is how a monospaced "…" tends to be misread; nothing else puts „ on its own.
        // Top to bottom, so a row recovered by a later reading pass lands between its neighbours.
        let order = rows.indices.sorted { a, b in
            let ya = rects[a].midY, yb = rects[b].midY
            if ya != yb { return ya < yb }
            if rects[a].minX != rects[b].minX { return rects[a].minX < rects[b].minX }
            return a < b
        }
        return order.map { i in
            let sorted = rows[i].enumerated().sorted { a, b in
                a.element.rect.minX != b.element.rect.minX ? a.element.rect.minX < b.element.rect.minX : a.offset < b.offset
            }
            return OcrLine(sorted.map { $0.element.text == "„" ? OcrWord("…", $0.element.rect) : $0.element })
        }
    }

    private static func continues(_ above: CGRect, _ below: CGRect) -> Bool {
        let small = min(above.height, below.height), big = max(above.height, below.height)
        if small / big < 0.5 { return false }
        let gap = below.minY - above.maxY
        if gap < -0.3 * big || gap > 0.9 * big { return false }
        let overlap = min(above.maxX, below.maxX) - max(above.minX, below.minX)
        return overlap > 0.3 * min(above.width, below.width)
    }

    /// Strips quotes, brackets and punctuation from both ends of a word.
    public static func cleanWord(_ s: String) -> String {
        let chars = Array(s)
        var a = 0, b = chars.count - 1
        while a <= b && !isLetterOrDigit(chars[a]) { a += 1 }
        while b >= a && !isLetterOrDigit(chars[b]) { b -= 1 }
        return a > b ? "" : String(chars[a...b])
    }

    private static func isLetterOrDigit(_ c: Character) -> Bool { c.isLetter || c.isNumber }

    private static let closers: Set<Character> = ["\"", "“", "”", "„", "»", "«", "'", "’", ")", "]"]

    private static func endsSentence(_ tokens: [Token], _ index: Int) -> Bool {
        var s = tokens[index].text
        while let c = s.last, closers.contains(c) { s.removeLast() }
        guard let last = s.last else { return false }
        if last == "!" || last == "?" { return true }
        if last == "…" || s.hasSuffix("..") {
            // A pause in the middle of a sentence ("eine Art … Witz") carries on in lower case.
            let next = index + 1 < tokens.count ? tokens[index + 1].clean : ""
            return next.isEmpty || !next.first!.isLowercase
        }
        if last != "." { return false }
        if abbreviations.contains(s.lowercased()) { return false }
        var body = s
        while body.last == "." { body.removeLast() }
        if body.isEmpty { return true }                                   // "..." on its own
        if body.allSatisfy(\.isWholeNumber) { return false }              // "3." (ordinal)
        if body.count == 1 && body.first!.isLetter { return false }       // initial
        return true
    }

    /// The first and last token of the sentence that contains the given token range.
    public func sentenceRange(para: Int, from: Int, to: Int) -> (a: Int, b: Int) {
        let tokens = paragraphs[para].tokens
        var a = from, b = to
        while a > 0 && !Self.endsSentence(tokens, a - 1) { a -= 1 }
        while b < tokens.count - 1 && !Self.endsSentence(tokens, b) { b += 1 }
        let reach = 28 // keep HUD walls of text from becoming one giant "sentence"
        return (max(a, from - reach), min(b, to + reach))
    }

    public func join(para: Int, _ a: Int, _ b: Int) -> String {
        paragraphs[para].tokens[a...b].map(\.text).joined(separator: " ")
    }
}
