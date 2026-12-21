import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI
import UniformTypeIdentifiers
import WortfangCore

/// State the word list window shares with the rest of the app: warnings and the hotkey recorder.
@MainActor
final class MainModel: ObservableObject {
    static let shared = MainModel()

    @Published private(set) var warning = ""
    @Published private(set) var hotkeyText = App.hotkeyText
    @Published private(set) var capturingHotkey = false
    @Published private(set) var hotkeyHint = MainModel.defaultHotkeyHint
    @Published private(set) var hasPermission = ScreenCapture.hasPermission
    private var monitor: Any?

    static let defaultHotkeyHint = "Pick something your game doesn't use. The same keys close the overlay again."

    func showWarning(_ text: String) { warning = text }
    func clearWarning() { warning = "" }

    func showHotkeyProblem() {
        if App.delegate.isMouseHotkey {
            showWarning("To use \(App.hotkeyText) as the hotkey, Wortfang needs Accessibility permission: turn Wortfang on under "
                        + "System Settings → Privacy & Security → Accessibility. Or pick a key under Settings.")
        } else {
            showWarning("The hotkey \(App.hotkeyText) is already used by another app. Pick a different one under Settings.")
        }
    }

    /// The mouse button became usable after the permission was given.
    func hotkeyReady() {
        clearWarning()
        hotkeyText = App.hotkeyText
        hotkeyHint = Self.mouseHint
    }

    func refreshPermission() { hasPermission = ScreenCapture.hasPermission }

    var isDefaultHotkey: Bool {
        App.settings.macHotkeyMouseButton == 0 && App.settings.macHotkeyKeyCode == AppSettings.defaultHotkeyKeyCode
            && App.settings.macHotkeyModifiers == AppSettings.defaultHotkeyModifiers
    }

    private static let mouseHint = "While Wortfang runs, this mouse button only opens and closes the overlay; other apps no longer see it."

    func startHotkeyCapture() {
        if capturingHotkey { endHotkeyCapture(); return }
        capturingHotkey = true
        App.delegate.unregisterHotkey()
        hotkeyText = "Press keys or a mouse button…"
        hotkeyHint = "Hold ⌃, ⌥ or ⌘ and press a key. A single F-key, a mouse side button or the middle button works too."
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseDown]) { [weak self] event in
            guard let self, self.capturingHotkey else { return event }
            if event.type == .otherMouseDown { self.captureMouse(event) } else { self.capture(event) }
            return nil
        }
    }

    private func capture(_ event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) { endHotkeyCapture(); return }
        let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
        let standalone = KeyNames.functionKeys[Int(event.keyCode)] != nil
        if flags.intersection([.control, .option, .command]).isEmpty && !standalone {
            hotkeyHint = "A plain key would get in the way of typing. Hold ⌃, ⌥ or ⌘ with it."
            return
        }
        let previous = (App.settings.macHotkeyKeyCode, App.settings.macHotkeyModifiers, App.settings.macHotkeyMouseButton)
        App.settings.macHotkeyKeyCode = UInt32(event.keyCode)
        App.settings.macHotkeyModifiers = KeyNames.carbonModifiers(flags)
        App.settings.macHotkeyMouseButton = 0
        capturingHotkey = false
        if App.delegate.registerHotkey() {
            App.saveSettings()
            clearWarning()
            endHotkeyCapture()
        } else {
            (App.settings.macHotkeyKeyCode, App.settings.macHotkeyModifiers, App.settings.macHotkeyMouseButton) = previous
            endHotkeyCapture("That combination is taken by another app, so the old hotkey was kept.")
        }
    }

    /// A side or middle mouse button can be the hotkey too, with or without ⌃, ⌥, ⇧ or ⌘.
    /// Left and right clicks stay ordinary clicks, so Cancel still works.
    private func captureMouse(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
        App.settings.macHotkeyMouseButton = event.buttonNumber
        App.settings.macHotkeyModifiers = KeyNames.carbonModifiers(flags)
        capturingHotkey = false
        App.saveSettings()
        if App.delegate.registerHotkey() {
            clearWarning()
            endHotkeyCapture(Self.mouseHint)
        } else {
            // Kept, not undone: it starts working as soon as the permission is given.
            MouseHotkey.requestPermission()
            showHotkeyProblem()
            endHotkeyCapture("Wortfang needs Accessibility permission to watch the mouse: turn it on under System Settings → "
                             + "Privacy & Security → Accessibility. The button works as soon as you do.")
        }
    }

    func resetHotkey() {
        capturingHotkey = false
        let previous = (App.settings.macHotkeyKeyCode, App.settings.macHotkeyModifiers, App.settings.macHotkeyMouseButton)
        App.settings.macHotkeyKeyCode = AppSettings.defaultHotkeyKeyCode
        App.settings.macHotkeyModifiers = AppSettings.defaultHotkeyModifiers
        App.settings.macHotkeyMouseButton = 0
        if App.delegate.registerHotkey() {
            App.saveSettings()
            clearWarning()
            endHotkeyCapture("Back to the default, \(App.hotkeyText).")
        } else {
            (App.settings.macHotkeyKeyCode, App.settings.macHotkeyModifiers, App.settings.macHotkeyMouseButton) = previous
            endHotkeyCapture("The default is taken by another app right now, so your hotkey was kept.")
        }
    }

    func endHotkeyCapture(_ hint: String? = nil) {
        capturingHotkey = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        let ok = App.delegate.hotkeyRegistered || App.delegate.registerHotkey()
        hotkeyHint = hint ?? (ok ? Self.defaultHotkeyHint
            : App.delegate.isMouseHotkey ? "Waiting for Accessibility permission (System Settings → Privacy & Security → Accessibility)."
            : "That combination is taken by another app. Please choose a different one.")
        hotkeyText = App.hotkeyText
    }

    // ───────────────────────── Offline dictionary ─────────────────────────

    @Published private(set) var dictStatus = ""
    @Published private(set) var dictButton = "Download"
    private var dictTask: Task<Void, Never>?

    private var pairName: String {
        let target = Languages.targets.first { $0.code == App.settings.targetLang }?.name ?? App.settings.targetLang
        return "\(Languages.nameOf(App.settings.sourceLang)) → \(target)"
    }

    func refreshDictionary() {
        if dictTask != nil { return } // a download is reporting its own progress
        if let info = App.translator.offline.installed(App.settings.sourceLang, App.settings.targetLang) {
            dictButton = "Remove"
            dictStatus = "\(pairName) is installed (\(info.headwords.formatted()) entries, from FreeDict). Single words now work without "
                + "the internet, and when the online translator refuses. Whole sentences still need it."
        } else {
            dictButton = "Download"
            dictStatus = "Get a free \(pairName) dictionary from FreeDict, so single words work without the internet "
                + "and when the online translator refuses. Whole sentences still need it."
        }
    }

    func dictionaryButton() {
        if let dictTask { dictTask.cancel(); return }
        let source = App.settings.sourceLang, target = App.settings.targetLang
        let dictionary = App.translator.offline
        if dictionary.installed(source, target) != nil {
            do {
                try dictionary.remove(source, target)
                refreshDictionary()
            } catch {
                dictStatus = "Couldn't remove it: " + error.localizedDescription
            }
            return
        }

        dictButton = "Cancel"
        dictTask = Task {
            var problem: String?
            do {
                try await dictionary.install(source, target) { step in
                    Task { @MainActor in if self.dictTask != nil { self.dictStatus = step } }
                }
            } catch let error as DictionaryError {
                problem = error.localizedDescription
            } catch {
                if !Task.isCancelled { problem = "Couldn't download the dictionary. Check your internet connection and try again." }
            }
            dictTask = nil
            refreshDictionary()
            if let problem { dictStatus = problem }
        }
    }
}

/// Word list, practice cards and settings. Closing it only hides it; the app lives in the menu bar.
struct MainView: View {
    @ObservedObject var model: MainModel
    @ObservedObject var vocab = App.vocab
    @State private var sourceLang = App.settings.sourceLang
    @State var tab = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            practiceSentence.padding(.top, 16).padding(.bottom, 14)
            TabView(selection: $tab) {
                WordListView(vocab: vocab).tabItem { Text("Word list") }.tag(0)
                PracticeView(vocab: vocab).tabItem { Text("Practice") }.tag(1)
                SettingsView(model: model, sourceLang: $sourceLang).tabItem { Text("Settings") }.tag(2)
            }
        }
        .padding(EdgeInsets(top: 18, leading: 24, bottom: 20, trailing: 24))
        .frame(minWidth: 760, minHeight: 520)
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Wortfang").font(.system(size: 28, weight: .semibold))
                HStack(spacing: 8) {
                    Text("In your game, press").foregroundStyle(.secondary)
                    Keycap(text: model.hotkeyText)
                    Text("and every word on screen becomes clickable.").foregroundStyle(.secondary)
                }
                .font(.system(size: 14))
            }
            Spacer()
            Button("Try the overlay now") { App.delegate.delayedOverlay() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
    }

    private var practiceSentence: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !model.hasPermission {
                HStack {
                    Text("Wortfang needs permission to see your screen before it can read it. Turn Wortfang on under "
                         + "Privacy & Security → Screen & System Audio Recording, then quit and reopen Wortfang.")
                        .foregroundColor(Palette.warn)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Open System Settings") { ScreenCapture.openPermissionSettings() }
                }
                .padding(.bottom, 8)
            }
            let ocrMissing = !OcrService.isLanguageAvailable(sourceLang)
            if !model.warning.isEmpty || ocrMissing {
                Text(ocrMissing ? OcrService.missingLanguageHelp(sourceLang) : model.warning)
                    .foregroundColor(Palette.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
            }
            Text("NO GAME OPEN? TRY IT ON THIS SENTENCE").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
            Text(Languages.get(sourceLang).sample).font(.custom("Georgia", size: 18)).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.1)))
    }
}

struct Keycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .padding(EdgeInsets(top: 2, leading: 9, bottom: 3, trailing: 9))
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.2)))
    }
}

// ───────────────────────── Word list ─────────────────────────

struct WordListView: View {
    @ObservedObject var vocab: VocabStore
    @State private var search = ""
    @State private var selection = Set<ObjectIdentifier>()

    private var shown: [VocabEntry] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let items = vocab.items.sorted { $0.added > $1.added }
        if q.isEmpty { return items }
        return items.filter {
            $0.word.localizedCaseInsensitiveContains(q) || $0.translation.localizedCaseInsensitiveContains(q) || $0.context.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(width: 220)
                Text(vocab.items.count == 1 ? "1 word" : "\(vocab.items.count) words").foregroundStyle(.secondary).padding(.leading, 8)
                Spacer()
                Button("Delete selected") { deleteSelected() }.disabled(selection.isEmpty)
                Button("Export for Anki…") { export() }
            }
            if vocab.items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "star").font(.system(size: 30)).foregroundColor(Palette.amber)
                    Text("Your word list is empty").font(.system(size: 16, weight: .semibold)).padding(.top, 4)
                    Text("Open the overlay, click a word and press Save. It will show up here.").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                header
                List(shown, id: \.id, selection: $selection) { entry in
                    WordRow(entry: entry, vocab: vocab)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .onDeleteCommand { deleteSelected() }
            }
        }
        .padding(.top, 12)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Word or sentence").frame(width: 230, alignment: .leading)
            Text("Translation (click to edit)").frame(width: 210, alignment: .leading)
            Text("Where you met it").frame(maxWidth: .infinity, alignment: .leading)
            Text("Added").frame(width: 90, alignment: .leading)
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
    }

    private func deleteSelected() {
        let selected = vocab.items.filter { selection.contains($0.id) }
        if selected.isEmpty { return }
        if selected.count > 1 {
            let alert = NSAlert()
            alert.messageText = "Remove \(selected.count) words from your list?"
            alert.addButton(withTitle: "Remove")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() != .alertFirstButtonReturn { return }
        }
        for entry in selected { vocab.remove(entry.word) }
        selection.removeAll()
    }

    private func export() {
        if vocab.items.isEmpty {
            info("There is nothing to export yet.")
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export word list"
        panel.nameFieldStringValue = "wortfang-words.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try vocab.exportTsv().write(to: url, atomically: true, encoding: .utf8)
            info("Saved. In Anki choose File → Import and pick this file.\nThe columns are: word, translation, sentence, sentence translation.")
        } catch {
            info("Couldn't save the file: \(error.localizedDescription)")
        }
    }

    private func info(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "Wortfang"
        alert.informativeText = text
        alert.runModal()
    }
}

struct WordRow: View {
    let entry: VocabEntry
    let vocab: VocabStore
    @State private var translation: String

    init(entry: VocabEntry, vocab: VocabStore) {
        self.entry = entry
        self.vocab = vocab
        _translation = State(initialValue: entry.translation)
    }

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMM yyyy"
        return f
    }()

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            (Text(entry.articlePrefix).font(.system(size: 13)).foregroundColor(.secondary)
                + Text(entry.word).font(.system(size: 15, weight: .semibold)))
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 230, alignment: .leading)
            TextField("", text: $translation, axis: .vertical)
                .textFieldStyle(.plain)
                .frame(width: 210, alignment: .leading)
                .onSubmit(commit)
                .onChange(of: translation) { _ in commit() }
            VStack(alignment: .leading, spacing: 2) {
                if !entry.context.isEmpty { Text(entry.context).fixedSize(horizontal: false, vertical: true) }
                if !entry.contextTranslation.isEmpty {
                    Text(entry.contextTranslation).font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(Self.dateFormat.string(from: entry.added)).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
        }
        .padding(.vertical, 6)
    }

    private func commit() {
        guard translation != entry.translation else { return }
        entry.translation = translation
        vocab.save()
    }
}

// ───────────────────────── Practice ─────────────────────────

struct PracticeView: View {
    @ObservedObject var vocab: VocabStore
    @State private var card: VocabEntry?
    @State private var answer = false

    var body: some View {
        Group {
            if vocab.items.isEmpty {
                Text("Save a few words first, then come back here to practise them.").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    cardView
                    HStack(spacing: 10) {
                        if answer {
                            Button("Didn't know it") { grade(false) }.controlSize(.large)
                            Button("Knew it") { grade(true) }.buttonStyle(.borderedProminent).controlSize(.large)
                        } else {
                            Button("Show the answer") { answer = true }.buttonStyle(.borderedProminent).controlSize(.large)
                        }
                    }
                    .padding(.top, 14)
                    let known = vocab.items.filter { $0.right > $0.wrong }.count
                    Text("\(vocab.items.count) words on your list  ·  \(known) you usually know")
                        .foregroundStyle(.secondary)
                        .padding(.top, 10)
                }
            }
        }
        .padding(.top, 12)
        .onAppear { if card == nil || !vocab.items.contains(where: { $0 === card }) { next() } }
    }

    private var cardView: some View {
        VStack(spacing: 0) {
            if let card {
                (Text(card.articlePrefix).font(.system(size: 22)).foregroundColor(.secondary)
                    + Text(card.word).font(.system(size: 34, weight: .semibold)))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if !card.context.isEmpty {
                    Text(card.context).font(.custom("Georgia", size: 15)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.top, 12)
                }
                VStack(spacing: 0) {
                    Text(card.translation.isEmpty ? "—" : card.translation).font(.system(size: 24)).foregroundColor(Color(argb: 0xFF8C_CBFF))
                        .multilineTextAlignment(.center)
                    Text(details(card)).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 6)
                    Text(card.contextTranslation).font(.system(size: 14)).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 12)
                }
                .padding(.top, 22)
                .opacity(answer ? 1 : 0)
            }
        }
        .frame(maxWidth: 640)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.1)))
    }

    private func details(_ card: VocabEntry) -> String {
        var details = card.details
        if let base = card.baseForm, !base.isEmpty, base.caseInsensitiveCompare(card.word) != .orderedSame {
            details = "base form: \(base)" + (details.isEmpty ? "" : "   ·   " + details)
        }
        return details
    }

    private func next() {
        let pool = vocab.items.filter { $0 !== card || vocab.items.count == 1 }
        guard !pool.isEmpty else { card = nil; return }
        // Words you keep missing come up more often.
        let weights = pool.map { min(max(3 + $0.wrong * 2 - $0.right, 1), 12) }
        var roll = Int.random(in: 0..<weights.reduce(0, +))
        var pick = 0
        while roll >= weights[pick] { roll -= weights[pick]; pick += 1 }
        card = pool[pick]
        answer = false
    }

    private func grade(_ knew: Bool) {
        guard let card else { return }
        if knew { card.right += 1 } else { card.wrong += 1 }
        vocab.save()
        next()
    }
}

// ───────────────────────── Settings ─────────────────────────

struct SettingsView: View {
    @ObservedObject var model: MainModel
    @Binding var sourceLang: String
    @State private var targetLang = App.settings.targetLang
    @State private var voice = App.settings.voice ?? ""
    @State private var dim = App.settings.dim
    @State private var scale = App.settings.ocrScale
    @State private var closeOnEmptyClick = App.settings.closeOnEmptyClick

    private static let scales: [(Double, String)] = [(0, "Automatic"), (1, "Normal (fastest)"), (1.5, "Enlarged 1.5×"), (2, "Enlarged 2× (small text)")]

    var body: some View {
        Form {
            Section {
                LabeledContent("Overlay hotkey") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Keycap(text: model.hotkeyText).frame(minWidth: 110)
                            Button(model.capturingHotkey ? "Cancel" : "Change…") { model.startHotkeyCapture() }
                            Button("Reset to \(App.defaultHotkeyText)") { model.resetHotkey() }
                                .disabled(!model.capturingHotkey && model.isDefaultHotkey)
                        }
                        Text(model.hotkeyHint).font(.system(size: 12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if App.delegate.isMouseHotkey && !App.delegate.hotkeyRegistered && !model.capturingHotkey {
                            Button("Open Accessibility settings") { MouseHotkey.openPermissionSettings() }
                        }
                    }
                }
                LabeledContent("Closing the overlay") {
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle("Close it when I click on empty space", isOn: $closeOnEmptyClick)
                        Text("Words, the translation card and the bars still work as usual. Esc and the hotkey always close it.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                LabeledContent("I'm learning") {
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("", selection: $sourceLang) {
                            ForEach(Languages.learnable, id: \.code) { l in
                                Text(OcrService.isLanguageAvailable(l.code) ? l.name : "\(l.name)  (not available)").tag(l.code)
                            }
                        }
                        .labelsHidden().frame(width: 240)
                        Text(OcrService.isLanguageAvailable(sourceLang) ? "The language your game is in." : OcrService.missingLanguageHelp(sourceLang))
                            .font(.system(size: 12))
                            .foregroundColor(OcrService.isLanguageAvailable(sourceLang) ? .secondary : Palette.warn)
                    }
                }
                LabeledContent("Translate into") {
                    Picker("", selection: $targetLang) {
                        ForEach(Languages.targets, id: \.code) { Text($0.name).tag($0.code) }
                    }
                    .labelsHidden().frame(width: 240)
                }
                LabeledContent("Offline dictionary") {
                    VStack(alignment: .leading, spacing: 6) {
                        Button(model.dictButton) { model.dictionaryButton() }
                        Text(model.dictStatus).font(.system(size: 12)).foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: 420, alignment: .leading)
                }
                LabeledContent("Pronunciation voice") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            let voices = Speaker.voices(for: sourceLang)
                            Picker("", selection: $voice) {
                                if voices.isEmpty { Text("No voice installed").tag("") }
                                ForEach(voices, id: \.id) { Text($0.name).tag($0.id) }
                            }
                            .labelsHidden().frame(width: 240).disabled(voices.isEmpty)
                            Button("Listen") { testVoice() }.disabled(voices.isEmpty)
                        }
                        Text("More voices: System Settings → Accessibility → Spoken Content → System voice → Manage Voices.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                LabeledContent("Darken the game") {
                    HStack {
                        Slider(value: $dim, in: 0...0.7).frame(width: 240)
                        Text("\(Int((dim * 100).rounded())) %").foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Text reading") {
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("", selection: $scale) {
                            ForEach(Self.scales, id: \.0) { Text($0.1).tag($0.0) }
                        }
                        .labelsHidden().frame(width: 240)
                        Text("If small or fancy game fonts are misread, try a larger setting. It takes a little longer.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Screen access") {
                    HStack {
                        Text(model.hasPermission ? "Allowed" : "Not allowed yet").foregroundColor(model.hasPermission ? .secondary : Palette.warn)
                        Button("Open System Settings") { ScreenCapture.openPermissionSettings() }
                    }
                }
                LabeledContent("Your data") {
                    HStack {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([App.dataDir]) }
                        Text(App.dataDir.path).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }
            Section("Good to know") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("•  The overlay works over full-screen games and videos. If a game captures the mouse, press the hotkey again or Esc to get back.")
                    Text("•  The overlay shows a frozen picture; the game itself keeps running underneath. Open it during dialogue or in a menu, not mid-fight.")
                    Text("•  Only the word you click and its sentence are sent to Google Translate (or to MyMemory when Google refuses). Answers are remembered, so known words work offline.")
                }
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .onChange(of: closeOnEmptyClick) { App.settings.closeOnEmptyClick = $0; App.saveSettings() }
        .onChange(of: sourceLang) { lang in
            App.settings.sourceLang = lang
            // Translating a language into itself helps nobody: move the other box out of the way.
            if App.settings.targetLang == lang {
                App.settings.targetLang = lang == "en" ? "de" : "en"
                targetLang = App.settings.targetLang
            }
            model.refreshDictionary()
            let voices = Speaker.voices(for: lang)
            voice = voices.contains { $0.id == App.settings.voice } ? (App.settings.voice ?? "") : (voices.first?.id ?? "")
            App.saveSettings()
        }
        .onChange(of: targetLang) { lang in
            if lang == App.settings.sourceLang {
                targetLang = App.settings.targetLang // same as the language being learned: keep the previous choice
                return
            }
            App.settings.targetLang = lang
            App.saveSettings()
            model.refreshDictionary()
        }
        .onChange(of: voice) { v in
            guard !v.isEmpty else { return }
            App.settings.voice = v
            App.saveSettings()
        }
        .onChange(of: dim) { d in
            App.settings.dim = (d * 100).rounded() / 100
            App.saveSettings()
        }
        .onChange(of: scale) { s in
            App.settings.ocrScale = s
            App.saveSettings()
        }
        .onAppear {
            model.refreshPermission()
            model.refreshDictionary()
            if voice.isEmpty { voice = Speaker.voices(for: sourceLang).first?.id ?? "" }
        }
    }

    private func testVoice() {
        let sample = Languages.get(sourceLang).sample.trimmingCharacters(in: CharacterSet(charactersIn: "„“”«» "))
        if let stop = sample.firstIndex(where: { ".!?".contains($0) }) {
            Speaker.speak(String(sample[...stop]))
        } else {
            Speaker.speak(sample)
        }
    }
}
