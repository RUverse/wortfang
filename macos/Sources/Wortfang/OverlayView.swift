import AppKit
import SwiftUI
import WortfangCore

extension Color {
    /// 0xAARRGGBB, as the Windows app writes its colours.
    init(argb: UInt32) {
        self.init(.sRGB, red: Double((argb >> 16) & 0xFF) / 255, green: Double((argb >> 8) & 0xFF) / 255,
                  blue: Double(argb & 0xFF) / 255, opacity: Double(argb >> 24) / 255)
    }
}

enum Palette {
    static let amber = Color(argb: 0xFFF5_B84B)
    static let accent = Color(argb: 0xFF8C_CBFF)
    static let muted = Color(argb: 0xFFA9_B1C4)
    static let subtle = Color(argb: 0xFF8C_94A8)
    static let soft = Color(argb: 0xFFD5_DAE6)
    static let warn = Color(argb: 0xFFFF_9E8A)
    static let faint = Color(argb: 0xFF7C_8499)
    static let panel = Color(argb: 0xEB14_1821)
    static let card = Color(argb: 0xF514_1821)
}

/// Draws the overlay; everything it shows comes from `OverlayModel`.
struct OverlayView: View {
    @ObservedObject var model: OverlayModel
    @FocusState private var lookupFocused: Bool
    @State private var pressed = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Image(decorative: model.image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: geo.size.width, height: geo.size.height)
                Color.black.opacity(App.settings.dim).allowsHitTesting(false)

                wordLayer.opacity(model.wordsShown ? 1 : 0)

                bar
                    .fixedSize()
                    .background(Measure { model.barSize = $0 })
                    .offset(x: model.barRect.minX, y: model.barRect.minY)
                    .opacity(model.barSize == .zero ? 0 : 1)

                lookup
                    .fixedSize()
                    .background(Measure { model.lookupSize = $0 })
                    .offset(x: model.lookupRect.minX, y: model.lookupRect.minY)
                    .opacity(model.lookupSize == .zero ? 0 : 1)

                if model.cardVisible {
                    card
                        .background(Measure { model.cardHeight = $0.height })
                        .offset(x: model.cardOrigin.x, y: model.cardOrigin.y)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .onAppear { model.viewSize = geo.size }
            .onChange(of: geo.size) { model.viewSize = $0 }
        }
        .environment(\.colorScheme, .dark)
        .onChange(of: model.focusLookupRequest) { _ in
            // Drop and retake focus, so the request lands even if SwiftUI still thinks the box has it.
            lookupFocused = false
            DispatchQueue.main.async { lookupFocused = true }
        }
    }

    // ───────────────────────── Word boxes ─────────────────────────

    private var wordLayer: some View {
        Canvas { ctx, _ in
            for (i, rect) in model.rects.enumerated() {
                guard let rect else { continue }
                let shape = Path(roundedRect: rect, cornerRadius: 4)
                switch model.style(i) {
                case .normal:
                    ctx.fill(shape, with: .color(Color(argb: 0x12FF_FFFF)))
                case .saved:
                    ctx.fill(shape, with: .color(Color(argb: 0x33F5_B84B)))
                    ctx.fill(Path(CGRect(x: rect.minX + 2, y: rect.maxY - 2, width: rect.width - 4, height: 2)), with: .color(Palette.amber))
                case .hover:
                    ctx.fill(shape, with: .color(Color(argb: 0x595A_B4FF)))
                    ctx.stroke(Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 4), with: .color(Palette.accent), lineWidth: 1)
                case .selected:
                    ctx.fill(shape, with: .color(Color(argb: 0x7A3F_9BEA)))
                    ctx.stroke(Path(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 4), with: .color(.white), lineWidth: 1.5)
                }
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let p): model.mouseMoved(p)
            case .ended: model.mouseExited()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !pressed {
                        pressed = true
                        model.mouseDown(value.startLocation)
                    }
                    model.mouseMoved(value.location)
                }
                .onEnded { _ in
                    pressed = false
                    model.mouseUp()
                }
        )
    }

    // ───────────────────────── Status bar ─────────────────────────

    private var bar: some View {
        HStack(spacing: 0) {
            Text("Wortfang").font(.system(size: 14, weight: .semibold)).foregroundColor(Palette.amber)
            Text(model.status)
                .font(.system(size: 13))
                .foregroundColor(model.statusWarn ? Palette.warn : .white)
                .frame(maxWidth: model.statusWarn ? 520 : nil, alignment: .leading)
                .fixedSize(horizontal: !model.statusWarn, vertical: true)
                .padding(.leading, 12)
            Rectangle().fill(Color.white.opacity(0.2)).frame(width: 1, height: 18).padding(.horizontal, 14)
            Text(model.hint).font(.system(size: 13)).foregroundColor(Palette.muted).padding(.trailing, 14)
            PillButton(symbol: "arrow.clockwise", help: "Read the screen again (R)") { Task { await model.refresh() } }
                .disabled(!model.refreshEnabled)
                .padding(.trailing, 6)
            PillButton(title: "Word list (\(model.listCount))") { model.showList() }
                .padding(.trailing, 6)
            PillButton(symbol: "xmark", help: "Back to the game (Esc)") { model.close() }
        }
        .padding(EdgeInsets(top: 7, leading: 14, bottom: 7, trailing: 7))
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.panel))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.2)))
    }

    // ───────────────────────── Lookup box ─────────────────────────

    private var lookup: some View {
        HStack(spacing: 0) {
            Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundColor(Palette.muted)
            ZStack(alignment: .leading) {
                if model.lookupText.isEmpty {
                    Text("Type a word  (Tab)").foregroundColor(Palette.faint).allowsHitTesting(false)
                }
                TextField("", text: $model.lookupText)
                    .textFieldStyle(.plain)
                    .foregroundColor(.white)
                    .focused($lookupFocused)
            }
            .font(.system(size: 14))
            .frame(width: 230)
            .padding(.leading, 9)
            .padding(.trailing, 6)
            PillButton(symbol: "xmark", size: 11, help: "Clear") { model.clearLookup() }
                .opacity(model.lookupText.isEmpty ? 0 : 1)
                .disabled(model.lookupText.isEmpty)
        }
        .padding(EdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 5))
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.panel))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.2)))
    }

    // ───────────────────────── Translation card ─────────────────────────

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                (Text(model.cardArticle.isEmpty ? "" : model.cardArticle + " ").font(.system(size: 17)).foregroundColor(Palette.subtle)
                    + Text(model.cardWord).font(.system(size: 24, weight: .semibold)).foregroundColor(.white))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 10)
                if model.hasVoice {
                    PillButton(symbol: "speaker.wave.2", size: 14, help: "Hear it (P)") { model.speak() }.padding(.trailing, 6)
                }
                PillButton(symbol: model.wordSaved ? "star.fill" : "star", size: 14, tint: model.wordSaved ? Palette.amber : .white,
                           help: model.wordSaved ? "Saved. Click to remove it (S)" : "Save to your word list (S)") { model.toggleSave() }
            }
            if let lemma = model.lemma {
                Text(AttributedString(lemma) + (model.lemmaMeaning.isEmpty ? AttributedString() : AttributedString("  =  ") + definable(model.lemmaMeaning)))
                    .font(.system(size: 13))
                    .foregroundColor(Palette.muted)
                    .tint(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
            Text(model.translationWarn || model.translation == "…" || model.translation == "—"
                 ? AttributedString(model.translation) : definable(model.translation))
                .font(.system(size: model.translationWarn ? 14 : 19))
                .foregroundColor(model.translationWarn ? Palette.warn : Palette.accent)
                .tint(Palette.accent)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            if !model.dict.isEmpty || model.cardOffline {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.dict, id: \.pos) { group in
                        (Text(group.pos + "   ").italic().foregroundColor(Palette.muted)
                            + Text(group.terms.enumerated().reduce(AttributedString()) { line, term in
                                line + AttributedString(term.offset > 0 ? ", " : "") + definable(term.element)
                            }).foregroundColor(Palette.soft))
                            .font(.system(size: 13.5))
                            .tint(Palette.soft)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if model.cardOffline {
                        Text("from your offline dictionary").font(.system(size: 11.5)).foregroundColor(Palette.subtle).padding(.top, 4)
                    }
                }
                .padding(.top, 6)
            }
            if let definition = model.definition {
                definitionBox(definition).padding(.top, 10)
            }
            if !model.sentenceRuns.isEmpty {
                Rectangle().fill(Color.white.opacity(0.15)).frame(height: 1).padding(.top, 14).padding(.bottom, 12)
                HStack {
                    Text("IN THIS SENTENCE").font(.system(size: 10.5, weight: .semibold)).foregroundColor(Palette.faint)
                    Spacer()
                    PillButton(symbol: model.sentenceSaved ? "star.fill" : "star", size: 12, tint: model.sentenceSaved ? Palette.amber : .white,
                               help: model.sentenceSaved ? "Sentence saved. Click to remove it (⇧S)" : "Save the whole sentence (⇧S)") {
                        model.toggleSaveSentence()
                    }
                }
                .padding(.bottom, 6)
                model.sentenceRuns.reduce(Text("")) { text, run in
                    text + Text(run.text)
                        .foregroundColor(run.highlighted ? Palette.amber : Color(argb: 0xFFE6_E9F0))
                        .fontWeight(run.highlighted ? .semibold : .regular)
                }
                .font(.system(size: 14.5))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                if !model.sentenceTranslation.isEmpty {
                    Text(model.sentenceTranslation)
                        .font(.system(size: 14))
                        .foregroundColor(Palette.muted)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 6)
                }
            }
        }
        .padding(EdgeInsets(top: 14, leading: 18, bottom: 16, trailing: 18))
        .frame(width: OverlayModel.cardWidth, alignment: .leading)
        .environment(\.openURL, OpenURLAction { url in
            model.openDefinitionLink(url)
            return .handled
        })
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.card))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.white.opacity(0.25)))
        .shadow(color: .black.opacity(0.55), radius: 14, y: 6)
    }
}

extension OverlayView {
    /// A piece of translation with each of its words clickable: a click explains the word. Only when translating
    /// into English, which is what English Wiktionary can explain.
    func definable(_ term: String) -> AttributedString {
        var out = AttributedString()
        for piece in Definable.pieces(term) {
            var run = AttributedString(piece.text)
            if model.canDefine && piece.isWord {
                var link = URLComponents()
                link.scheme = "wortfang-define"
                link.host = "word"
                link.queryItems = [URLQueryItem(name: "w", value: piece.text)] + (piece.phrase.map { [URLQueryItem(name: "p", value: $0)] } ?? [])
                run.link = link.url
            }
            out += run
        }
        return out
    }

    func definitionBox(_ definition: OverlayModel.Definition) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            switch definition {
            case .message(let text):
                Text(text).font(.system(size: 13)).foregroundColor(Palette.muted).fixedSize(horizontal: false, vertical: true)
            case .found(let head, let note, let groups):
                HStack(alignment: .top, spacing: 6) {
                    (Text(head).font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
                        + Text(note.map { "   " + $0 } ?? "").font(.system(size: 12)).foregroundColor(Palette.subtle))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button { model.hideDefinition() } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundColor(Palette.subtle)
                            .padding(EdgeInsets(top: 3, leading: 6, bottom: 3, trailing: 0)).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help("Hide the definition")
                }
                ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                    if !group.pos.isEmpty {
                        Text(group.pos).italic().font(.system(size: 12)).foregroundColor(Palette.muted).padding(.top, 5)
                    }
                    ForEach(Array(group.terms.prefix(index == 0 ? 3 : 2).enumerated()), id: \.offset) { n, text in
                        (Text(group.terms.count > 1 ? "\(n + 1).  " : "").foregroundColor(Palette.subtle) + Text(text).foregroundColor(Palette.soft))
                            .font(.system(size: 13))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("from Wiktionary").font(.system(size: 11)).foregroundColor(Palette.subtle).padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(EdgeInsets(top: 9, leading: 12, bottom: 10, trailing: 12))
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))
    }
}

/// A small rounded button in the overlay's style.
struct PillButton: View {
    var title: String?
    var symbol: String?
    var size: CGFloat = 13
    var tint: Color = .white
    var help: String?
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    init(title: String? = nil, symbol: String? = nil, size: CGFloat = 13, tint: Color = .white, help: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.size = size
        self.tint = tint
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Group {
                if let symbol { Image(systemName: symbol).font(.system(size: size)) } else { Text(title ?? "").font(.system(size: size)) }
            }
            .foregroundColor(tint)
            .padding(.horizontal, symbol == nil ? 11 : 9)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(hovering && enabled ? 0.27 : 0.13)))
            .opacity(enabled ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(help ?? "")
    }
}

/// Reports the size of the view it is the background of.
struct Measure: View {
    let onChange: (CGSize) -> Void

    var body: some View {
        GeometryReader { geo in
            Color.clear
                .onAppear { onChange(geo.size) }
                .onChange(of: geo.size) { onChange($0) }
        }
    }
}

/// The overlay's window: borderless, above everything including full-screen apps, and able to take the keyboard
/// without taking the active-app status away from the game.
final class OverlayPanel: NSPanel {
    var keyHandler: ((NSEvent) -> Bool)?
    var onRightClick: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, keyHandler?(event) == true { return }
        if event.type == .rightMouseUp {
            onRightClick?()
            return
        }
        super.sendEvent(event)
    }
}

@MainActor
final class OverlayController: NSObject, NSWindowDelegate {
    let model: OverlayModel
    let panel: OverlayPanel
    let host: NSHostingView<OverlayView>
    var onClose: (() -> Void)?
    private var shownAt = Date()

    init(capture: Capture, testMode: Bool = false) {
        model = OverlayModel(capture: capture, testMode: testMode)
        panel = OverlayPanel(contentRect: capture.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        host = NSHostingView(rootView: OverlayView(model: model))
        super.init()

        panel.title = "Wortfang overlay"
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = true
        panel.backgroundColor = .black
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.acceptsMouseMovedEvents = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.contentView = host
        panel.setFrame(capture.frame, display: false)
        panel.delegate = self

        panel.keyHandler = { [weak self] event in
            guard let self else { return false }
            return self.model.handleKey(event, typing: self.panel.firstResponder is NSTextView)
        }
        panel.onRightClick = { [weak self] in self?.model.close() }
        model.onClose = { [weak self] in self?.finish() }
        model.onShowList = { App.delegate.showMain() }
        model.unfocusLookup = { [weak self] in _ = self?.panel.makeFirstResponder(nil) }
        model.windowNumber = { [weak self] in self?.panel.windowNumber ?? 0 }
    }

    func show() {
        shownAt = Date()
        panel.makeKeyAndOrderFront(nil)
        _ = panel.makeFirstResponder(nil)
        model.start()
    }

    func close() { model.close() }

    private func finish() {
        panel.orderOut(nil)
        panel.close()
        NSCursor.arrow.set()
        onClose?()
    }

    func windowDidResignKey(_ notification: Notification) {
        if model.testMode || model.closing { return }
        if Date().timeIntervalSince(shownAt) < 0.8 {
            // Focus bounced back to the game while we were still opening: take it again instead of vanishing.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.model.closing else { return }
                self.panel.makeKeyAndOrderFront(nil)
            }
            return
        }
        // If the player switches away, don't leave a frozen picture of the game on top of everything.
        DispatchQueue.main.async { [weak self] in self?.model.close() }
    }
}
