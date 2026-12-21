import CoreGraphics
import Foundation
import Vision
import WortfangCore

enum OcrError: LocalizedError {
    case languageMissing(String)

    var errorDescription: String? {
        switch self {
        case .languageMissing(let code): return OcrService.missingLanguageHelp(code)
        }
    }
}

/// Reads text from a screenshot with the text recognition built into macOS (Vision).
enum OcrService {
    /// Languages Vision can read, as codes such as "de-DE".
    static let supportedLanguages: [String] = {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        return (try? request.supportedRecognitionLanguages()) ?? []
    }()

    static func visionLanguage(_ code: String) -> String? {
        supportedLanguages.first { $0.lowercased().hasPrefix(code.lowercased()) }
    }

    static func isLanguageAvailable(_ code: String) -> Bool { visionLanguage(code) != nil }

    static func missingLanguageHelp(_ code: String) -> String {
        "This version of macOS can't read \(Languages.nameOf(code)) text. Text recognition for more languages comes with newer versions of macOS."
    }

    /// Reads the screen several ways at once and merges what each finds. One pass misses things: light text on a
    /// coloured button, a short word on its own line. The passes differ in what they look at: the picture as it is,
    /// the brightest colour channel (coloured text, text on saturated backgrounds) and the darkest channel
    /// (pale text on colour).
    /// - Parameter scaleSetting: 0 = pick automatically; otherwise an upscale factor.
    static func readScreen(_ image: CGImage, lang: String, scaleSetting: Double) throws -> [OcrLine] {
        guard let language = visionLanguage(lang) else { throw OcrError.languageMissing(lang) }
        let pixels = Pixels(image)
        let scale = scaleSetting > 0 ? scaleSetting : min(max(3000.0 / Double(image.width), 1.0), 2.0)

        let filters: [((UInt8, UInt8, UInt8) -> UInt8)?] = [nil, { max($0, $1, $2) }, { min($0, $1, $2) }]
        var passes = [[OcrLine]](repeating: [], count: filters.count)
        var failure: Error?
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: filters.count) { i in
            do {
                let lines = try recognize(pixels.image(filter: filters[i]), language: language, scale: scale)
                lock.lock(); passes[i] = lines; lock.unlock()
            } catch {
                lock.lock(); failure = error; lock.unlock()
            }
        }
        if let failure, passes.allSatisfy(\.isEmpty) { throw failure }
        return OcrMerge.merge(passes)
    }

    /// One reading of an image. Word rectangles come back in the image's pixels, measured from the top left.
    static func recognize(_ source: CGImage, language: String, scale: Double) throws -> [OcrLine] {
        let work = abs(scale - 1) > 0.01 ? resized(source, by: scale) ?? source : source
        let factor = Double(work.width) / Double(source.width)

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [language]
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = false
        try VNImageRequestHandler(cgImage: work, options: [:]).perform([request])

        let w = Double(work.width), h = Double(work.height)
        var lines: [OcrLine] = []
        for observation in request.results ?? [] {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = candidate.string
            var words: [OcrWord] = []
            var index = text.startIndex
            while index < text.endIndex {
                guard let start = text[index...].firstIndex(where: { !$0.isWhitespace }) else { break }
                let end = text[start...].firstIndex(where: \.isWhitespace) ?? text.endIndex
                index = end
                guard let box = try? candidate.boundingBox(for: start..<end)?.boundingBox else { continue }
                // Vision measures from the bottom left, in fractions of the image.
                let rect = CGRect(x: box.minX * w / factor, y: (1 - box.maxY) * h / factor,
                                  width: box.width * w / factor, height: box.height * h / factor)
                words.append(OcrWord(String(text[start..<end]), rect))
            }
            if !words.isEmpty { lines.append(OcrLine(words)) }
        }
        return lines
    }

    private static func resized(_ image: CGImage, by scale: Double) -> CGImage? {
        let w = Int(Double(image.width) * scale), h = Int(Double(image.height) * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}

/// The screenshot's pixels, copied out once so every pass can read them at the same time.
struct Pixels {
    let width: Int, height: Int
    let bytes: [UInt8] // BGRA

    init(_ image: CGImage) {
        width = image.width
        height = image.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        data.withUnsafeMutableBytes { buffer in
            let ctx = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            ctx?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        bytes = data
    }

    /// The picture as it is, or turned to grey by `filter(r, g, b)`.
    func image(filter: ((UInt8, UInt8, UInt8) -> UInt8)?) -> CGImage {
        var out = bytes
        if let filter {
            var i = 0
            while i < out.count {
                let v = filter(bytes[i + 2], bytes[i + 1], bytes[i])
                out[i] = v; out[i + 1] = v; out[i + 2] = v; out[i + 3] = 255
                i += 4
            }
        }
        let provider = CGDataProvider(data: Data(out) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }
}
