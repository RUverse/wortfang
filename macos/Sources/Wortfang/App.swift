import AppKit
import SwiftUI
import WortfangCore

/// What the whole app shares: where the data lives, the settings, the word list and the translator.
enum App {
    static var dataDir = URL(fileURLWithPath: NSHomeDirectory())
    static var settings = AppSettings()
    static var vocab = VocabStore(fileURL: nil)
    static var translator = Translator(cacheURL: nil) { (App.settings.sourceLang, App.settings.targetLang) }

    static var hotkeyText: String {
        settings.macHotkeyMouseButton > 0
            ? KeyNames.describe(mouseButton: settings.macHotkeyMouseButton, modifiers: settings.macHotkeyModifiers)
            : KeyNames.describe(keyCode: settings.macHotkeyKeyCode, modifiers: settings.macHotkeyModifiers)
    }
    static var defaultHotkeyText: String {
        KeyNames.describe(keyCode: AppSettings.defaultHotkeyKeyCode, modifiers: AppSettings.defaultHotkeyModifiers)
    }

    static func saveSettings() { settings.save(to: dataDir.appendingPathComponent("settings.json")) }

    static func load(dataDir: URL) {
        self.dataDir = dataDir
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        settings = AppSettings.load(from: dataDir.appendingPathComponent("settings.json"))
        vocab = VocabStore.load(from: dataDir.appendingPathComponent("wordlist.json"))
        translator = Translator(cacheURL: dataDir.appendingPathComponent("translation-cache.json"),
                                dictionaryRoot: dataDir.appendingPathComponent("dictionaries", isDirectory: true)) {
            (App.settings.sourceLang, App.settings.targetLang)
        }
    }

    @MainActor static var delegate: AppDelegate { NSApp.delegate as! AppDelegate }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let showNotification = Notification.Name("io.github.ruverse.wortfang.show")

    private let hotkey = Hotkey()
    private let mouseHotkey = MouseHotkey()
    private var permissionTimer: Timer?
    private var statusItem: NSStatusItem?
    private var overlayItem: NSMenuItem?
    private var overlay: OverlayController?
    private var opening = false
    private var mainWindow: NSWindow?
    private(set) var hotkeyRegistered = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        let dataDir = argAfter(args, "--data").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Wortfang", isDirectory: true)
        App.load(dataDir: dataDir)
        installMainMenu()

        if args.contains(where: { $0.hasPrefix("--test-") }) {
            Task { @MainActor in
                let code = await SelfTest.run(args)
                App.translator.flush()
                exit(code)
            }
            return
        }

        // Already running: ask that copy to show its window, then leave.
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0 != .current }) {
            DistributedNotificationCenter.default().postNotificationName(Self.showNotification, object: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }
        DistributedNotificationCenter.default().addObserver(forName: Self.showNotification, object: nil, queue: .main) { [weak self] _ in
            self?.showMain()
        }

        hotkey.onPress = { [weak self] in self?.toggleOverlay() }
        mouseHotkey.onPress = { [weak self] in self?.toggleOverlay() }
        createStatusItem()
        let ok = registerHotkey()
        showMain()
        if !ok { MainModel.shared.showHotkeyProblem() }
        if !ScreenCapture.hasPermission { MainModel.shared.refreshPermission() }

        // The first reading loads the text recognition model, which takes a while; do it now rather than in the overlay.
        DispatchQueue.global(qos: .utility).async {
            if let language = OcrService.visionLanguage(App.settings.sourceLang), let image = Pixels.blank() {
                _ = try? OcrService.recognize(image, language: language, scale: 1)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMain()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        unregisterHotkey()
        App.translator.flush()
    }

    private func argAfter(_ args: [String], _ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    // ───────────────────────── Hotkey ─────────────────────────

    var isMouseHotkey: Bool { App.settings.macHotkeyMouseButton > 0 }

    @discardableResult
    func registerHotkey() -> Bool {
        unregisterHotkey()
        if isMouseHotkey {
            hotkeyRegistered = mouseHotkey.register(button: App.settings.macHotkeyMouseButton, modifiers: App.settings.macHotkeyModifiers)
            if !hotkeyRegistered { waitForAccessibility() }
        } else {
            hotkeyRegistered = hotkey.register(keyCode: App.settings.macHotkeyKeyCode, modifiers: App.settings.macHotkeyModifiers)
        }
        overlayItem?.title = "Open overlay  (\(App.hotkeyText))"
        statusItem?.button?.toolTip = "Wortfang: press \(App.hotkeyText) in your game"
        return hotkeyRegistered
    }

    func unregisterHotkey() {
        hotkey.unregister()
        mouseHotkey.unregister()
        hotkeyRegistered = false
    }

    /// A mouse button needs Accessibility permission. Once it is given in System Settings, the button starts working
    /// without a restart.
    private func waitForAccessibility() {
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                guard self.isMouseHotkey, !self.hotkeyRegistered else { return timer.invalidate() }
                guard MouseHotkey.hasPermission else { return }
                timer.invalidate()
                if self.registerHotkey() { MainModel.shared.hotkeyReady() }
            }
        }
    }

    // ───────────────────────── Overlay ─────────────────────────

    func toggleOverlay() {
        if let overlay {
            overlay.close()
            return
        }
        guard !opening else { return }
        opening = true
        Task { @MainActor in
            defer { opening = false }
            do {
                let capture = try await ScreenCapture.grab() // must happen before any of our own windows appear
                let controller = OverlayController(capture: capture)
                controller.onClose = { [weak self] in self?.overlay = nil }
                overlay = controller
                controller.show()
            } catch {
                MainModel.shared.showWarning(error.localizedDescription)
                MainModel.shared.refreshPermission()
                showMain()
            }
        }
    }

    /// Opens the overlay after a moment, so a menu or button has time to disappear from the screen first.
    func delayedOverlay() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            if self?.overlay == nil { self?.toggleOverlay() }
        }
    }

    // ───────────────────────── Main window and menu bar ─────────────────────────

    func showMain() {
        if mainWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 760),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "Wortfang"
            window.contentMinSize = NSSize(width: 760, height: 520)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentViewController = NSHostingController(rootView: MainView(model: MainModel.shared))
            window.setContentSize(NSSize(width: 960, height: 760))
            window.center()
            window.setFrameAutosaveName("WortfangMain")
            mainWindow = window
        }
        // In the Dock and the app switcher while the window is open; only in the menu bar otherwise.
        NSApp.setActivationPolicy(.regular)
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === mainWindow else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    private func createStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "character.book.closed", accessibilityDescription: "Wortfang")

        let menu = NSMenu()
        let open = NSMenuItem(title: "Open overlay", action: #selector(menuOverlay), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let list = NSMenuItem(title: "Word list and settings…", action: #selector(menuMain), keyEquivalent: "")
        list.target = self
        menu.addItem(list)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Wortfang", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        item.menu = menu

        statusItem = item
        overlayItem = open
    }

    @objc private func menuOverlay() { delayedOverlay() }
    @objc private func menuMain() { showMain() }

    /// A menu bar for when the word list window is in front, and the key equivalents (⌘C, ⌘V, ⌘Q) text fields rely on.
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Wortfang", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Wortfang", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Wortfang", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.mainMenu = main
        NSApp.windowsMenu = window
    }
}

extension Pixels {
    /// A small white picture, enough to make text recognition load its model.
    static func blank() -> CGImage? {
        let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)
        ctx?.setFillColor(.white)
        ctx?.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
        return ctx?.makeImage()
    }
}
