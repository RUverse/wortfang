// Draws the app icon (an .iconset folder for iconutil) and a fake German RPG screenshot used for testing.
// The Mac twin of tools/make-assets.ps1.
//   swift make-assets.swift <iconset folder> <sample.png>
import AppKit

let args = CommandLine.arguments
guard args.count == 3 else {
    print("usage: swift make-assets.swift <Wortfang.iconset> <sample-game.png>")
    exit(2)
}

func rgb(_ r: Int, _ g: Int, _ b: Int, _ a: Int = 255) -> NSColor {
    NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: CGFloat(a) / 255)
}

/// Draws into a bitmap whose origin is the top left, like the Windows script.
func render(_ width: Int, _ height: Int, _ draw: () -> Void) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    ctx.cgContext.translateBy(x: 0, y: CGFloat(height))
    ctx.cgContext.scaleBy(x: 1, y: -1)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx.cgContext, flipped: true)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func text(_ s: String, font: String, _ px: CGFloat, bold: Bool = false, _ color: NSColor, _ x: CGFloat, _ y: CGFloat) {
    var f = NSFont(name: font, size: px) ?? NSFont.systemFont(ofSize: px)
    if bold { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
    (s as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: f, .foregroundColor: color])
}

// ── Icon ─────────────────────────────────────────────────────────────────────
func iconPNG(_ size: Int) -> Data {
    render(size, size) {
        let s = CGFloat(size)
        let r = s * 0.22
        rgb(20, 24, 33).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: s, height: s), xRadius: r, yRadius: r).fill()
        let font = NSFontManager.shared.convert(NSFont(name: "Georgia", size: s * 0.56)!, toHaveTrait: .boldFontMask)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: rgb(245, 184, 75)]
        let w = ("W" as NSString).size(withAttributes: attrs)
        ("W" as NSString).draw(at: NSPoint(x: (s - w.width) / 2, y: (s - w.height) / 2 - s * 0.04), withAttributes: attrs)
        // underline: the "clickable word" motif
        rgb(140, 203, 255).setFill()
        NSRect(x: s * 0.24, y: s * 0.78, width: s * 0.52, height: max(1, s * 0.06)).fill()
    }
}

let iconset = URL(fileURLWithPath: args[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try iconPNG(size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try iconPNG(size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}

// ── Fake game screenshot (1920x1080) ─────────────────────────────────────────
let sample = render(1920, 1080) {
    NSGradient(starting: rgb(38, 52, 74), ending: rgb(92, 70, 58))!.draw(in: NSRect(x: 0, y: 0, width: 1920, height: 1080), angle: 90)
    rgb(30, 40, 38).setFill()
    NSBezierPath(ovalIn: NSRect(x: -300, y: 560, width: 1500, height: 900)).fill()
    NSBezierPath(ovalIn: NSRect(x: 900, y: 620, width: 1600, height: 900)).fill()
    rgb(24, 28, 34).setFill()
    NSRect(x: 1380, y: 300, width: 110, height: 420).fill()
    let roof = NSBezierPath()
    roof.move(to: NSPoint(x: 1360, y: 300)); roof.line(to: NSPoint(x: 1435, y: 190)); roof.line(to: NSPoint(x: 1510, y: 300)); roof.close()
    roof.fill()

    let white = rgb(236, 232, 222), gold = rgb(226, 190, 110), grey = rgb(190, 194, 204), panel = rgb(12, 14, 20, 205)

    // quest tracker, top right
    panel.setFill(); NSRect(x: 1420, y: 60, width: 440, height: 170).fill(using: .sourceOver)
    text("Aktuelle Aufgabe", font: "Helvetica Neue", 22, bold: true, gold, 1440, 76)
    text("Finde den verschollenen Händler", font: "Helvetica Neue", 21, white, 1440, 116)
    text("Durchsuche die Ruinen am Fluss", font: "Helvetica Neue", 19, grey, 1440, 152)
    text("Belohnung: 250 Goldmünzen", font: "Helvetica Neue", 19, grey, 1440, 184)

    // HUD, top left
    text("Gesundheit  84 / 100", font: "Helvetica Neue", 20, bold: true, white, 60, 60)
    text("Ausdauer  61 / 100", font: "Helvetica Neue", 20, bold: true, white, 60, 94)

    // dialogue box
    panel.setFill(); NSRect(x: 260, y: 760, width: 1400, height: 260).fill(using: .sourceOver)
    text("Hauptmann Brandt", font: "Palatino", 30, bold: true, gold, 300, 780)
    let lines = [
        "Nimm dieses Schwert, Fremder. Die Straßen nach Süden sind gefährlich",
        "geworden, seit die Räuber das alte Kloster besetzt haben. Sprich mit dem",
        "Schmied, bevor du aufbrichst. Er schuldet mir noch einen Gefallen und wird dir eine or-",
        "dentliche Rüstung schmieden, wenn du ihm meinen Namen nennst.",
    ]
    for (i, line) in lines.enumerated() { text(line, font: "Palatino", 31, white, 300, 832 + CGFloat(i) * 44) }
    text("[E]  Weiter", font: "Helvetica Neue", 20, grey, 1500, 986)
}
try sample.write(to: URL(fileURLWithPath: args[2]))
print("icon: \(iconset.path)")
print("sample: \(args[2])")
