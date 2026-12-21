import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory) // lives in the menu bar; the Dock icon appears only while the word list window is open
    app.run()
}
