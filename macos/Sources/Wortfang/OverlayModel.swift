import AppKit
import SwiftUI
import WortfangCore

/// The overlay's state and behaviour: a frozen picture of the screen with every recognised word clickable.
/// A port of OverlayWindow.xaml.cs in the Windows app; the view (OverlayView) only draws what is here.
@MainActor
final class OverlayModel: ObservableObject {
    struct Selection: Equatable {
        var para: Int, a: Int, b: Int
    }

    struct Run: Hashable {
        var text: String
        var highlighted: Bool
    }

    enum BoxStyle { case normal, saved, hover, selected }

    /// What the card shows about a word of the translation that was clicked.
    enum Definition: Equatable {
        case message(String)
        case found(head: String, note: String?, groups: [DictGroup])
    }

    static let cardWidth: CGFloat = 430
    static let edge: CGFloat = 16

    let testMode: Bool
    private(set) var capture: Capture

    @Published private(set) var image: CGImage
    @Published private(set) var status = "Reading the screen…"
    @Published private(set) var statusWarn = false
    @Published private(set) var wordsShown = false
    @Published private(set) var rects: [CGRect?] = []
    @Published private(set) var hover = -1
    @Published private(set) var selection: Selection?
    @Published private(set) var refreshEnabled = false
    @Published private(set) var listCount = 0

    @Published private(set) var barAtBottom = false
    @Published private(set) var lookupAtBottom = false
    @Published private(set) var lookupStacked = false
    @Published var lookupText = ""
    @Published private(set) var focusLookupRequest = 0

    @Published private(set) var cardVisible = false
    @Published private(set) var cardArticle = ""
    @Published private(set) var cardWord = ""
    @Published private(set) var lemma: String?
    @Published private(set) var translation = "…"
    @Published private(set) var translationWarn = false
    @Published private(set) var dict: [DictGroup] = []
    @Published private(set) var cardOffline = false     // the answer came from the downloaded dictionary
    @Published private(set) var lemmaMeaning = ""       // the base form's translation, shown after the lemma line
    @Published private(set) var definition: Definition?
    @Published private(set) var sentenceRuns: [Run] = []
    @Published private(set) var sentenceTranslation = ""
    @Published private(set) var wordSaved = false
    @Published private(set) var sentenceSaved = false
    @Published private(set) var cardOrigin = CGPoint.zero

    var viewSize = CGSize.zero { didSet { if viewSize != oldValue { buildBoxes() } } }
    var barSize = CGSize.zero { didSet { if barSize != oldValue { placeBars() } } }
    var lookupSize = CGSize.zero { didSet { if lookupSize != oldValue { placeBars() } } }
    var cardHeight: CGFloat = 0 { didSet { if cardHeight != oldValue { positionCard() } } }

    let hasVoice: Bool
    let hint: String

    /// Hooks the window controller fills in.
    var onClose: (() -> Void)?
    var onShowList: (() -> Void)?
    var unfocusLookup: (() -> Void)?
    var windowNumber: () -> Int = { 0 }

    private var text: ScreenText?
    private var dragStart = -1
    private var anchor = CGRect.null
    private var paraRect = CGRect.null
    private var request = 0
    private(set) var closing = false
    private var reading = true        // the screen is being read; a refresh has to wait
    private var emptyClick = false    // the mouse went down on empty space, with "click empty space to close" on
    private var typed = false         // the card shows a word typed into the lookup box, not one clicked on screen
    private var readyTask: Task<Void, Never>?

    // What the card currently shows
    private var curText = ""
    private var curSentence = ""
    private var curSentenceTr = ""
    private var curBaseTr = ""
    private var curBase = ""          // dictionary form, when the clicked word is an inflected one
    private var curBaseArticle = ""   // der/die/das of that dictionary form
    private var curArticle = ""       // der/die/das of the clicked word itself
    private var curResult: TranslationResult?
    private var savedEntry: VocabEntry?
    private var savedSentence: VocabEntry?

    init(capture: Capture, testMode: Bool = false) {
        self.capture = capture
        self.testMode = testMode
        image = capture.image
        hasVoice = !Speaker.voices(for: App.settings.sourceLang).isEmpty
        hint = "Click a word  ·  drag for a phrase  ·  S save word  ·  ⇧S save sentence  ·  P listen  ·  R refresh  ·  "
            + (App.settings.closeOnEmptyClick ? "Esc or a click on empty space closes" : "Esc or \(App.hotkeyText) to close")
        listCount = App.vocab.items.count
    }

    /// Reads the screen. The returned task completes once the word boxes are up.
    @discardableResult
    func start() -> Task<Void, Never> {
        let task = Task { await readScreen() }
        readyTask = task
        return task
    }

    func close() {
        if closing { return }
        closing = true
        request += 1
        onClose?()
    }

    // ───────────────────────── Reading the screen ─────────────────────────

    private func readScreen() async {
        let image = capture.image
        let lang = App.settings.sourceLang, scale = App.settings.ocrScale
        do {
            let lines = try await Task.detached(priority: .userInitiated) {
                try OcrService.readScreen(image, lang: lang, scaleSetting: scale)
            }.value
            if closing { return }
            text = ScreenText.build(lines)
            buildBoxes()
            let count = text!.paragraphs.reduce(0) { $0 + $1.tokens.filter(\.clickable).count }
            status = count == 0 ? "No text found on this screen" : "\(count) words found"
            if testMode { wordsShown = true } else { withAnimation(.easeOut(duration: 0.14)) { wordsShown = true } }
        } catch {
            status = error.localizedDescription
            statusWarn = true
        }
        reading = false
        refreshEnabled = true
    }

    /// Takes a new picture of the screen and reads it again, for when the game or video has moved on. The overlay
    /// is left out of the picture, so it stays where it is and keeps the keyboard throughout.
    func refresh() async {
        if reading || closing || testMode { return }
        reading = true
        refreshEnabled = false

        hideCard()
        dragStart = -1
        hover = -1
        text = nil
        rects = []
        wordsShown = false
        status = "Reading the screen…"
        statusWarn = false
        do {
            capture = try await ScreenCapture.regrab(capture, excludingWindow: windowNumber())
            if closing { return }
            image = capture.image
        } catch {
            status = "Couldn't capture the screen: " + error.localizedDescription
            statusWarn = true
            reading = false
            refreshEnabled = true
            return
        }
        await readScreen()
    }

    private func buildBoxes() {
        guard let text, viewSize.width > 0 else { return }
        let sx = viewSize.width / CGFloat(capture.image.width), sy = viewSize.height / CGFloat(capture.image.height)
        var rects = [CGRect?](repeating: nil, count: text.words.count)
        for w in text.words where token(w).clickable {
            // Use the line's height for every word in it, so a row of boxes sits level.
            rects[w.index] = CGRect(x: w.px.minX * sx - 3, y: w.lineTop * sy - 3, width: w.px.width * sx + 6, height: (w.lineBottom - w.lineTop) * sy + 6)
        }
        self.rects = rects
        if let selection {
            anchor = anchorOfSelection()
            paraRect = rectOfParagraph(selection.para)
            positionCard()
        }
        placeBars()
    }

    // ───────────────────────── Bars ─────────────────────────

    var barRect: CGRect {
        let y = barAtBottom ? viewSize.height - Self.edge - barSize.height : Self.edge
        return CGRect(x: (viewSize.width - barSize.width) / 2, y: y, width: barSize.width, height: barSize.height)
    }

    var lookupRect: CGRect {
        let past = lookupStacked ? barSize.height + 8 : 0
        let y = lookupAtBottom ? viewSize.height - Self.edge - past - lookupSize.height : Self.edge + past
        return CGRect(x: Self.edge, y: y, width: lookupSize.width, height: lookupSize.height)
    }

    /// Keeps the status bar and the lookup box off the game's text: at the top normally, at the bottom if text sits there.
    private func placeBars() {
        guard viewSize.width > 0, barSize.width > 0, lookupSize.width > 0 else { return }
        lookupStacked = false
        barAtBottom = false
        if coversText(barRect) {
            barAtBottom = true
            if coversText(barRect) { barAtBottom = false }
        }
        lookupAtBottom = false
        if coversText(lookupRect) {
            lookupAtBottom = true
            if coversText(lookupRect) { lookupAtBottom = false }
        }
        // On a narrow screen the two would run into each other: stack them.
        if lookupAtBottom == barAtBottom && lookupRect.intersects(barRect) { lookupStacked = true }
        if typed {
            anchor = lookupRect
            paraRect = lookupRect
            positionCard()
        }
    }

    private func coversText(_ rect: CGRect) -> Bool {
        let area = rect.insetBy(dx: -6, dy: -6)
        return rects.contains { $0?.intersects(area) == true }
    }

    private func rectOfParagraph(_ para: Int) -> CGRect {
        guard let text else { return .null }
        var r = CGRect.null
        for t in text.paragraphs[para].tokens {
            for wi in t.words { if let box = rects[safe: wi] ?? nil { r = r.union(box) } }
        }
        return r
    }

    private func token(_ w: WordBox) -> Token { text!.paragraphs[w.para].tokens[w.token] }

    private func isSelected(_ w: WordBox) -> Bool {
        guard let s = selection else { return false }
        return w.para == s.para && w.token >= s.a && w.token <= s.b
    }

    func style(_ i: Int) -> BoxStyle {
        guard let text else { return .normal }
        let w = text.words[i]
        if isSelected(w) { return .selected }
        if i == hover { return .hover }
        if App.vocab.contains(token(w).clean) { return .saved }
        return .normal
    }

    // ───────────────────────── Mouse ─────────────────────────

    private func hitWord(_ p: CGPoint) -> Int {
        rects.firstIndex { $0?.contains(p) == true } ?? -1
    }

    private func setHover(_ i: Int) {
        if i == hover { return }
        hover = i
        (i >= 0 ? NSCursor.pointingHand : NSCursor.arrow).set()
    }

    private func setSelection(_ sel: Selection?) {
        if sel != selection { selection = sel }
    }

    func mouseMoved(_ p: CGPoint) {
        guard let text else { return }
        let i = hitWord(p)
        if dragStart >= 0 {
            let start = text.words[dragStart]
            if i >= 0, text.words[i].para == start.para {
                let t = text.words[i].token
                setSelection(Selection(para: start.para, a: min(start.token, t), b: max(start.token, t)))
            }
            return
        }
        setHover(i)
    }

    func mouseExited() {
        if dragStart < 0 { setHover(-1) }
    }

    func mouseDown(_ p: CGPoint) {
        guard let text else { return }
        let i = hitWord(p)
        hideCard()
        unfocusLookup?()
        if i < 0 {
            // Close on release, not here: otherwise the game underneath would get the second half of this click.
            if App.settings.closeOnEmptyClick { emptyClick = true }
            return
        }
        let w = text.words[i]
        dragStart = i
        setSelection(Selection(para: w.para, a: w.token, b: w.token))
    }

    func mouseUp() {
        if emptyClick {
            emptyClick = false
            close()
            return
        }
        if dragStart < 0 { return }
        dragStart = -1
        if selection != nil { Task { await showCard() } }
    }

    // ───────────────────────── Keyboard ─────────────────────────

    /// Keys pressed while the overlay has the keyboard. Returns true when the key was used.
    func handleKey(_ event: NSEvent, typing: Bool) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) { return false } // ⌘C, ⌘V, ⌘A belong to the text field
        let key = (event.charactersIgnoringModifiers ?? "").lowercased()
        let enter = event.keyCode == 36 || event.keyCode == 76
        switch event.keyCode {
        case 53: // Esc
            if cardVisible { hideCard() } else { close() }
            return true
        case 48: // Tab
            if typing { unfocusLookup?() } else { focusLookupRequest += 1 }
            return true
        default:
            break
        }
        if typing {
            if enter { Task { await lookupTyped() }; return true }
            return false // letters belong to the box, not to the S, P and R shortcuts
        }
        if key == "r" || event.keyCode == 96 /* F5 */ {
            Task { await refresh() }
            return true
        }
        if cardVisible && (key == "s" || enter) {
            if flags.contains(.shift) { toggleSaveSentence() } else { toggleSave() }
            return true
        }
        if cardVisible && (key == "p" || event.keyCode == 49 /* space */) {
            speak()
            return true
        }
        return false
    }

    // ───────────────────────── The translation card ─────────────────────────

    func hideCard() {
        request += 1
        typed = false
        cardVisible = false
        setSelection(nil)
    }

    /// Looks up what is in the lookup box. Pressing Enter again on the same word saves it, like Enter on a clicked word.
    func lookupTyped() async {
        let raw = lookupText.trimmingCharacters(in: .whitespacesAndNewlines)
        let single = !raw.contains(where: \.isWhitespace)
        let query = single ? ScreenText.cleanWord(raw) : raw
        if query.isEmpty { return }
        if typed && cardVisible && query.caseInsensitiveCompare(curText) == .orderedSame {
            toggleSave()
            return
        }
        setSelection(nil)
        typed = true
        await present(query, single: single, sentence: "", runs: [], anchor: lookupRect, paraRect: lookupRect)
    }

    func clearLookup() {
        lookupText = ""
        if typed { hideCard() }
        focusLookupRequest += 1
    }

    private func anchorOfSelection() -> CGRect {
        guard let text, let s = selection else { return .null }
        var r = CGRect.null
        for t in s.a...s.b {
            for wi in text.paragraphs[s.para].tokens[t].words { if let box = rects[safe: wi] ?? nil { r = r.union(box) } }
        }
        return r
    }

    private func showCard() async {
        guard let text, let s = selection else { return }
        let tokens = text.paragraphs[s.para].tokens
        let single = s.a == s.b
        let query = single ? tokens[s.a].clean : ScreenText.cleanWord(text.join(para: s.para, s.a, s.b))
        if query.isEmpty { hideCard(); return }

        let (sa, sb) = text.sentenceRange(para: s.para, from: s.a, to: s.b)
        let inSentence = sb - sa > s.b - s.a
        let sentence = inSentence ? text.join(para: s.para, sa, sb) : ""
        var runs: [Run] = []
        if inSentence {
            for t in sa...sb { runs.append(Run(text: tokens[t].text + (t < sb ? " " : ""), highlighted: t >= s.a && t <= s.b)) }
        }
        typed = false
        await present(query, single: single, sentence: sentence, runs: runs, anchor: anchorOfSelection(), paraRect: rectOfParagraph(s.para))
    }

    /// Fills the card for a word or phrase, places it next to `anchor` and fetches the translations.
    private func present(_ query: String, single: Bool, sentence: String, runs: [Run], anchor: CGRect, paraRect: CGRect) async {
        let hasContext = !sentence.isEmpty
        request += 1
        let req = request
        curText = query
        curSentence = sentence
        curSentenceTr = ""
        curBaseTr = ""
        curBase = ""
        curBaseArticle = ""
        curArticle = ""
        curResult = nil
        savedEntry = nil
        savedSentence = nil

        renderWord()
        renderLemma()
        hideDefinition()
        translation = "…"
        translationWarn = false
        cardOffline = false
        dict = []
        sentenceRuns = hasContext ? runs : []
        sentenceTranslation = hasContext ? "…" : ""

        updateSaveButtons()
        self.anchor = anchor
        self.paraRect = paraRect
        cardVisible = true
        positionCard()

        let translator = App.translator
        let wordTask = Task { single ? try await translator.translateWord(query) : try await translator.translate(query) }
        let sentenceTask = hasContext ? Task { try await translator.translate(sentence) } : nil
        // Written like an ordinary noun ("Kragen"), the article can be looked up straight away. Capitals
        // ("FEHLSCHLAG") and a typed "kragen" hide whether it is a noun; that waits for the dictionary form.
        let asWritten = single && query.first!.isUppercase && !Translator.isAllCaps(query)
        if asWritten { Task { await showArticle(query, req) } }

        do {
            let r = try await wordTask.value
            if req != request { return }
            curResult = r
            translation = r.text.isEmpty ? "—" : r.text
            let hasBase = !(r.baseForm ?? "").isEmpty && r.baseForm!.caseInsensitiveCompare(query) != .orderedSame
            if hasBase && curBase.isEmpty { setBase(r.baseForm!, req) }
            if single && !asWritten {
                let noun: Bool = if let base = r.baseForm, let first = base.first { first.isUppercase } else { Translator.isAllCaps(query) }
                if noun {
                    // Show a typed noun the way it is spelled ("kragen" → "Kragen"), unless it is already on the list as typed.
                    if typed && !hasBase && !App.vocab.contains(query), let base = r.baseForm {
                        curText = base
                        renderWord()
                        updateSaveButtons()
                    }
                    Task { await showArticle(Translator.titleCase(query), req) }
                }
            }
            dict = Array(r.dict.prefix(3))
            cardOffline = r.offline
            if let savedEntry, savedEntry.translation.isEmpty {
                savedEntry.translation = r.text
                syncSavedEntry()
            }
        } catch {
            if req != request { return }
            translation = error is TranslatorBusyError
                ? "The translation service is limiting requests from your connection right now. Try again in a few minutes."
                : "Couldn't reach the translator. Check your internet connection."
            translationWarn = true
        }

        if let sentenceTask {
            do {
                let sr = try await sentenceTask.value
                if req != request { return }
                curSentenceTr = sr.text
                sentenceTranslation = sr.text
                if let savedEntry, savedEntry.contextTranslation.isEmpty {
                    savedEntry.contextTranslation = sr.text
                    App.vocab.save()
                }
                if let savedSentence, savedSentence.translation.isEmpty {
                    savedSentence.translation = sr.text
                    App.vocab.save()
                }
            } catch {
                if req != request { return }
                sentenceTranslation = curResult?.offline == true ? "Whole sentences need the online translator." : ""
            }
        }
    }

    private func renderWord() {
        cardArticle = curArticle
        cardWord = curText
    }

    private func renderLemma() {
        if curBase.isEmpty {
            lemma = nil
            lemmaMeaning = ""
            return
        }
        let article = curBaseArticle.isEmpty ? "" : curBaseArticle + " "
        lemma = "base form: \(article)\(curBase)"
        lemmaMeaning = curBaseTr
    }

    private func setBase(_ baseForm: String, _ req: Int) {
        if baseForm.caseInsensitiveCompare(curBase) == .orderedSame { return }
        curBase = baseForm
        curBaseTr = ""
        renderLemma()
        Task { await showBaseFormMeaning(baseForm, req) }
    }

    /// An inflected form on its own often translates oddly ("verschollenen" → "lost ones"); the dictionary form says it better.
    private func showBaseFormMeaning(_ baseForm: String, _ req: Int) async {
        // The card already shows the base form itself; its meaning is a bonus.
        guard let r = try? await App.translator.translate(baseForm), req == request, curBase == baseForm else { return }
        if r.text.isEmpty || r.text.caseInsensitiveCompare(baseForm) == .orderedSame { return }
        curBaseTr = r.text
        renderLemma()
        syncSavedEntry()
    }

    /// Looks up der/die/das. For "Klöstern" the article belongs to the base form ("das Kloster"), so it goes on that line.
    private func showArticle(_ word: String, _ req: Int) async {
        // No article is fine; the translation does not depend on it.
        guard let info = await App.translator.article(word), req == request else { return }
        if let base = info.baseForm {
            setBase(base, req)
            curBaseArticle = info.article
            renderLemma()
        } else {
            curArticle = info.article
            renderWord()
        }
        syncSavedEntry()
    }

    // ───────────────────────── Definitions of the translation ─────────────────────────

    private var defRequest = 0

    var canDefine: Bool { App.translator.canDefine }

    func hideDefinition() {
        defRequest += 1
        definition = nil
    }

    /// Explains a word of the translation, for the times when the translation is itself a word you don't know
    /// ("elegy"). A short phrase around it is tried whole first ("station house").
    func showDefinition(_ word: String, phrase: String?) async {
        defRequest += 1
        let req = defRequest, card = request
        definition = .message("Looking up “\(word)”…")
        var found: TranslationResult?
        do {
            if let phrase { found = try await App.translator.define(phrase) }
            if found == nil { found = try await App.translator.define(word) }
        } catch {
            if req == defRequest && card == request { definition = .message("Couldn't reach the dictionary. Check your internet connection.") }
            return
        }
        guard req == defRequest, card == request else { return }
        guard let found else {
            definition = .message("No definition found for “\(word)”.")
            return
        }
        definition = .found(head: found.baseForm ?? word, note: found.text.isEmpty ? nil : "\(word): \(found.text)",
                            groups: Array(found.dict.prefix(2)))
    }

    /// A click on a word of the translation arrives as a link.
    func openDefinitionLink(_ url: URL) {
        guard url.scheme == "wortfang-define",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let word = items.first(where: { $0.name == "w" })?.value else { return }
        let phrase = items.first { $0.name == "p" }?.value
        Task { await showDefinition(word, phrase: phrase) }
    }

    func describeDefinition() -> String {
        switch definition {
        case nil: return "(nothing)"
        case .message(let text): return text
        case .found(let head, let note, let groups):
            return ([head] + (note.map { [$0] } ?? []) + groups.map { "\($0.pos): \($0.terms.joined(separator: " / "))" }).joined(separator: " | ")
        }
    }

    private func syncSavedEntry() {
        guard let savedEntry else { return }
        savedEntry.article = curArticle
        savedEntry.baseForm = curBase.isEmpty ? curResult?.baseForm : curBase
        savedEntry.details = currentDetails()
        App.vocab.save()
    }

    private func currentDetails() -> String {
        var parts: [String] = []
        if !curBase.isEmpty {
            let article = curBaseArticle.isEmpty ? "" : curBaseArticle + " "
            parts.append(curBaseTr.isEmpty ? "\(article)\(curBase)" : "\(article)\(curBase) = \(curBaseTr)")
        }
        if let curResult {
            parts.append(contentsOf: curResult.dict.prefix(3).map { "\($0.pos): \($0.terms.joined(separator: ", "))" })
        }
        return parts.joined(separator: "; ")
    }

    private func positionCard() {
        guard cardVisible, !anchor.isNull else { return }
        let gap: CGFloat = 12, edge: CGFloat = 12, tooFar: CGFloat = 320
        let W = viewSize.width, H = viewSize.height
        let w = Self.cardWidth, h = cardHeight
        var x = min(max(anchor.minX, edge), max(edge, W - w - edge))
        let y: CGFloat

        // First choice: just outside the paragraph, so the lines around the word stay readable.
        let para = paraRect.isNull ? anchor : paraRect
        let belowPara = para.maxY + gap, abovePara = para.minY - gap - h
        let belowDist = belowPara + h <= H - edge ? belowPara - anchor.maxY : .greatestFiniteMagnitude
        let aboveDist = abovePara >= edge ? anchor.minY - (abovePara + h) : .greatestFiniteMagnitude

        if min(belowDist, aboveDist) <= tooFar {
            y = belowDist <= aboveDist ? belowPara : abovePara
        } else if para.maxX + gap + w <= W - edge || para.minX - gap - w >= edge {
            // Beside the paragraph, level with the word.
            x = para.maxX + gap + w <= W - edge ? para.maxX + gap : para.minX - gap - w
            y = min(max(anchor.minY - 16, edge), max(edge, H - h - edge))
        } else {
            // A wall of text: sit directly under (or over) the word itself.
            let below = anchor.maxY + gap, above = anchor.minY - gap - h
            y = below + h <= H - edge ? below : above >= edge ? above : max(edge, H - h - edge)
        }
        cardOrigin = CGPoint(x: x, y: y)
    }

    private func updateSaveButtons() {
        wordSaved = App.vocab.contains(curText)
        sentenceSaved = !curSentence.isEmpty && App.vocab.contains(curSentence)
        listCount = App.vocab.items.count
    }

    /// Puts the whole sentence on the list as an entry of its own (the word entry keeps it as context either way).
    func toggleSaveSentence() {
        guard cardVisible, !curSentence.isEmpty else { return }
        if App.vocab.contains(curSentence) {
            App.vocab.remove(curSentence)
            savedSentence = nil
        } else {
            let entry = VocabEntry(word: curSentence, lang: App.settings.sourceLang)
            entry.translation = curSentenceTr
            entry.source = capture.sourceTitle
            savedSentence = entry
            App.vocab.add(entry)
        }
        updateSaveButtons()
    }

    func toggleSave() {
        guard cardVisible, !curText.isEmpty else { return }
        if App.vocab.contains(curText) {
            App.vocab.remove(curText)
            savedEntry = nil
        } else {
            let entry = VocabEntry(word: curText, lang: App.settings.sourceLang)
            entry.article = curArticle
            entry.baseForm = curBase.isEmpty ? curResult?.baseForm : curBase
            entry.translation = curResult?.text ?? ""
            entry.details = currentDetails()
            entry.context = curSentence
            entry.contextTranslation = curSentenceTr
            entry.source = capture.sourceTitle
            savedEntry = entry
            App.vocab.add(entry)
        }
        updateSaveButtons()
        objectWillChange.send() // saved words are drawn differently
    }

    func speak() { Speaker.speak(curText) }

    func showList() {
        close()
        onShowList?()
    }

    // ───────────────────────── Self-test helpers ─────────────────────────

    /// Selects words by their text, as if the player had clicked (or dragged from first to last).
    func simulateSelect(_ first: String, _ last: String?, save: Bool, saveSentence: Bool) async -> Bool {
        guard let text else { return false }
        guard let start = text.words.first(where: { token($0).clean.caseInsensitiveCompare(first) == .orderedSame }) else { return false }
        let a = start.token
        var b = a
        if let last {
            guard let end = text.words.first(where: { $0.para == start.para && $0.token >= a && token($0).clean.caseInsensitiveCompare(last) == .orderedSame })
            else { return false }
            b = end.token
        }
        setSelection(Selection(para: start.para, a: a, b: b))
        await showCard()
        if save && !App.vocab.contains(curText) { toggleSave() }
        if saveSentence && !App.vocab.contains(curSentence) { toggleSaveSentence() }
        return true
    }

    /// Types into the lookup box and presses Enter.
    func simulateType(_ typed: String, save: Bool) async {
        lookupText = typed
        await lookupTyped()
        if save && !App.vocab.contains(curText) { toggleSave() }
    }

    /// Presses and releases the mouse on empty space.
    func simulateEmptyClick() {
        mouseDown(CGPoint(x: -100, y: -100))
        mouseUp()
    }

    func describeText() -> String {
        guard let text else { return "(nothing read)" }
        return text.paragraphs.indices.map { "[\($0)] " + text.join(para: $0, 0, text.paragraphs[$0].tokens.count - 1) }.joined(separator: "\n")
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
