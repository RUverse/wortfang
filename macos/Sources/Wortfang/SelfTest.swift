import AppKit
import SwiftUI
import WortfangCore

/// Headless checks used while developing (never needed for normal use), as in the Windows app:
///   --test-overlay image.png out.png [--click Wort] [--to Wort] [--type Wort] [--empty-click] [--save] [--save-sentence] [--report file]
///   --test-ocr image.png report.txt [--find Wort,Wort] [--words]
///   --test-main out.png [--tab n]
///   --test-capture report.txt
/// Combine with --data folder to keep test data away from the real word list.
@MainActor
enum SelfTest {
    static func run(_ args: [String]) async -> Int32 {
        func arg(_ name: String, _ offset: Int = 1) -> String? {
            guard let i = args.firstIndex(of: name), i + offset < args.count else { return nil }
            return args[i + offset]
        }
        let errorURL = App.dataDir.appendingPathComponent("selftest-error.txt")
        do {
            if let image = arg("--test-overlay"), let output = arg("--test-overlay", 2) {
                let cg = try ScreenCapture.loadFile(image)
                // One point per pixel, far off screen.
                let frame = CGRect(x: -30000, y: 0, width: cg.width, height: cg.height)
                let capture = Capture(image: cg, displayID: 0, frame: frame, sourceTitle: "Self-test")
                let start = Date()
                let controller = OverlayController(capture: capture, testMode: true)
                controller.panel.orderFront(nil)
                await controller.model.start().value
                var report = "read in \(Int(Date().timeIntervalSince(start) * 1000)) ms\n" + controller.model.describeText() + "\n"

                if let click = arg("--click") {
                    let found = await controller.model.simulateSelect(click, arg("--to"), save: args.contains("--save"), saveSentence: args.contains("--save-sentence"))
                    report += "select '\(click)': \(found ? "ok" : "NOT FOUND")\n"
                }
                if let typed = arg("--type") {
                    await controller.model.simulateType(typed, save: args.contains("--save"))
                    report += "typed '\(typed)'\n"
                }
                if args.contains("--empty-click") {
                    var closed = false
                    controller.onClose = { closed = true }
                    controller.model.simulateEmptyClick()
                    report += "empty click: \(closed ? "overlay closed" : "overlay still open")\n"
                    if closed {
                        if let reportPath = arg("--report") { try report.write(toFile: reportPath, atomically: true, encoding: .utf8) }
                        return 0
                    }
                }
                try await Task.sleep(nanoseconds: 2_500_000_000) // let the article and base-form lookups land
                try snapshot(controller.host, to: output)
                if let reportPath = arg("--report") { try report.write(toFile: reportPath, atomically: true, encoding: .utf8) }
                controller.panel.close()
                return 0
            }

            if let image = arg("--test-ocr"), let reportPath = arg("--test-ocr", 2) {
                // Compares ways of reading one image: --test-ocr image report.txt [--find word,word]
                let targets = (arg("--find") ?? "").split(separator: ",").map(String.init)
                let cg = try ScreenCapture.loadFile(image)
                guard let language = OcrService.visionLanguage(App.settings.sourceLang) else {
                    throw OcrError.languageMissing(App.settings.sourceLang)
                }
                var report = "image \(cg.width)x\(cg.height)\n"
                func found(_ words: [String]) -> String {
                    targets.filter { t in words.contains { $0.localizedCaseInsensitiveContains(t) } }.joined(separator: ", ")
                }
                for scale in [1.0, 1.5, 2.0] {
                    let start = Date()
                    let words = try OcrService.recognize(cg, language: language, scale: scale).flatMap(\.words).map(\.text)
                    report += "single pass x\(scale)  \(words.count) words \(Int(Date().timeIntervalSince(start) * 1000)) ms   found: \(found(words))\n"
                    if args.contains("--words") { report += "      " + words.joined(separator: " ") + "\n" }
                }
                let start = Date()
                let merged = try OcrService.readScreen(cg, lang: App.settings.sourceLang, scaleSetting: App.settings.ocrScale)
                let all = merged.flatMap(\.words).map(\.text)
                report += "merged passes  \(all.count) words \(Int(Date().timeIntervalSince(start) * 1000)) ms   found: \(found(all))\n"
                let text = ScreenText.build(merged)
                for i in text.paragraphs.indices {
                    report += "   [\(i)] \(text.join(para: i, 0, text.paragraphs[i].tokens.count - 1))\n"
                }
                try report.write(toFile: reportPath, atomically: true, encoding: .utf8)
                let missing = targets.filter { t in !all.contains { $0.localizedCaseInsensitiveContains(t) } }
                return missing.isEmpty ? 0 : 3
            }

            if let output = arg("--test-main") {
                let tab = Int(arg("--tab") ?? "0") ?? 0
                let host = NSHostingView(rootView: MainView(model: MainModel.shared, tab: tab))
                let window = NSWindow(contentRect: NSRect(x: -30000, y: 0, width: 960, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: .aqua) // the cached picture leaves out the window background; keep text dark on light
                window.contentView = host
                window.orderFront(nil)
                try await Task.sleep(nanoseconds: 900_000_000)
                try snapshot(host, to: output, background: .windowBackgroundColor)
                return 0
            }

            if let reportPath = arg("--test-capture") {
                let start = Date()
                let cap = try await ScreenCapture.grab()
                let grabMs = Int(Date().timeIntervalSince(start) * 1000)
                let pixels = Pixels(cap.image)
                var sum = 0, samples = 0
                for y in stride(from: 0, to: pixels.height, by: 40) {
                    for x in stride(from: 0, to: pixels.width, by: 40) {
                        let i = (y * pixels.width + x) * 4
                        sum += (Int(pixels.bytes[i]) + Int(pixels.bytes[i + 1]) + Int(pixels.bytes[i + 2])) / 3
                        samples += 1
                    }
                }
                let ocrStart = Date()
                let lines = try OcrService.readScreen(cap.image, lang: App.settings.sourceLang, scaleSetting: App.settings.ocrScale)
                let ocrMs = Int(Date().timeIntervalSince(ocrStart) * 1000)
                try ("display \(cap.image.width)x\(cap.image.height) at \(cap.frame)\n"
                    + "grab \(grabMs) ms, average brightness \(sum / max(1, samples)) (0 would mean a black capture)\n"
                    + "ocr \(ocrMs) ms, \(lines.count) lines, \(lines.reduce(0) { $0 + $1.words.count }) words\n")
                    .write(toFile: reportPath, atomically: true, encoding: .utf8)
                return 0
            }
            return 2
        } catch {
            try? "\(error)".write(to: errorURL, atomically: true, encoding: .utf8)
            return 1
        }
    }

    private static func snapshot(_ view: NSView, to path: String, background: NSColor? = nil) throws {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CocoaError(.fileWriteUnknown) }
        view.cacheDisplay(in: view.bounds, to: rep)
        var out = rep
        if let background, let flat = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
                                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            // Window contents are drawn on the window's own background, which the cached view leaves out.
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: flat)
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                background.setFill()
                NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill()
            }
            rep.draw(in: NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
            NSGraphicsContext.restoreGraphicsState()
            out = flat
        }
        guard let png = out.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: URL(fileURLWithPath: path))
    }
}
