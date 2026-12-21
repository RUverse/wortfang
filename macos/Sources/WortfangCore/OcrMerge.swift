import CoreGraphics

/// One recognised word and where it sits on the screenshot, in pixels from the top left.
public struct OcrWord: Equatable {
    public var text: String
    public var rect: CGRect

    public init(_ text: String, _ rect: CGRect) {
        self.text = text
        self.rect = rect
    }
}

public struct OcrLine: Equatable {
    public var words: [OcrWord]

    public init(_ words: [OcrWord]) {
        self.words = words
    }
}

public enum OcrMerge {
    /// Keeps everything from the first pass and adds words from the others that fall where nothing was found yet.
    public static func merge(_ passes: [[OcrLine]]) -> [OcrLine] {
        guard var lines = passes.first else { return [] }
        var taken = lines.flatMap { $0.words.map(\.rect) }

        func overlaps(_ r: CGRect) -> Bool {
            for t in taken {
                let i = t.intersection(r)
                if !i.isNull, i.width * i.height >= 0.3 * min(t.width * t.height, r.width * r.height) { return true }
            }
            return false
        }

        for pass in passes.dropFirst() {
            for line in pass {
                // Runs of new words from one line stay together, so they still read as a line.
                var run: [OcrWord] = []
                func flush() {
                    if run.isEmpty { return }
                    lines.append(OcrLine(run))
                    taken.append(contentsOf: run.map(\.rect))
                    run = []
                }
                for word in line.words {
                    // Extra passes also produce specks read as "I" or "l"; a real find has at least two letters.
                    let usable = word.text.filter(\.isLetter).count >= 2 && !overlaps(word.rect)
                    if usable { run.append(word) } else { flush() }
                }
                flush()
            }
        }
        return lines
    }
}
