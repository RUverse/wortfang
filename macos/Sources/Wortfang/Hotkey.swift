import AppKit
import Carbon.HIToolbox

/// A system-wide hotkey through Carbon's RegisterEventHotKey: works in any app and needs no extra permission.
final class Hotkey {
    var onPress: (() -> Void)?
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            let me = Unmanaged<Hotkey>.fromOpaque(userData!).takeUnretainedValue()
            DispatchQueue.main.async { me.onPress?() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    /// Returns false when another app already holds the combination.
    @discardableResult
    func register(keyCode: UInt32, modifiers: UInt32) -> Bool {
        unregister()
        let id = EventHotKeyID(signature: OSType(0x5746_4E47), id: 1) // 'WFNG'
        return RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }
}

/// A side or middle mouse button as the hotkey. Carbon hotkeys take only keys, so an event tap watches the mouse
/// buttons instead. The chosen button is kept from the app underneath, or a side button would also go "back" in
/// the browser; that is what needs Accessibility permission (System Settings → Privacy & Security → Accessibility).
final class MouseHotkey {
    var onPress: (() -> Void)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var button = 0
    private var modifiers: UInt32 = 0
    private var swallowRelease = false

    static var hasPermission: Bool { AXIsProcessTrusted() }

    /// Shows the system's request for Accessibility permission (once; after that it only opens the list).
    static func requestPermission() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }

    static func openPermissionSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// Returns false when Wortfang may not watch the mouse yet.
    @discardableResult
    func register(button: Int, modifiers: UInt32) -> Bool {
        unregister()
        self.button = button
        self.modifiers = modifiers
        let mask = CGEventMask(1 << CGEventType.otherMouseDown.rawValue) | CGEventMask(1 << CGEventType.otherMouseUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                                          callback: { _, type, event, info in
                                              Unmanaged<MouseHotkey>.fromOpaque(info!).takeUnretainedValue().handle(type, event)
                                          },
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        return true
    }

    func unregister() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
        swallowRelease = false
    }

    /// Runs for every press of a mouse button other than left and right. It has to answer at once, or the whole
    /// mouse lags, so the overlay is opened afterwards.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if Int(event.getIntegerValueField(.mouseEventButtonNumber)) == button {
            if type == .otherMouseDown && KeyNames.carbonModifiers(event.flags) == modifiers {
                swallowRelease = true
                DispatchQueue.main.async { [weak self] in self?.onPress?() }
                return nil
            }
            if type == .otherMouseUp && swallowRelease {
                swallowRelease = false
                return nil
            }
        }
        return Unmanaged.passUnretained(event)
    }
}

/// Names keys the way macOS menus do: ⌃⌥⇧⌘ followed by the key as the current keyboard layout labels it.
enum KeyNames {
    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var mods: UInt32 = 0
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        return mods
    }

    static func carbonModifiers(_ flags: CGEventFlags) -> UInt32 {
        var mods: UInt32 = 0
        if flags.contains(.maskControl) { mods |= UInt32(controlKey) }
        if flags.contains(.maskAlternate) { mods |= UInt32(optionKey) }
        if flags.contains(.maskShift) { mods |= UInt32(shiftKey) }
        if flags.contains(.maskCommand) { mods |= UInt32(cmdKey) }
        return mods
    }

    static func symbols(_ modifiers: UInt32) -> String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s
    }

    static func describe(keyCode: UInt32, modifiers: UInt32) -> String { symbols(modifiers) + name(keyCode: keyCode) }

    /// "Mouse side button (back)", with any modifiers in front: "⌥ Middle mouse button".
    static func describe(mouseButton: Int, modifiers: UInt32) -> String {
        let mods = symbols(modifiers)
        return mods.isEmpty ? mouseButtonName(mouseButton) : mods + " " + mouseButtonName(mouseButton)
    }

    static func mouseButtonName(_ button: Int) -> String {
        switch button {
        case 2: "Middle mouse button"
        case 3: "Mouse side button (back)"
        case 4: "Mouse side button (forward)"
        default: "Mouse button \(button + 1)"
        }
    }

    static let functionKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    private static let special: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "⎋",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
    ]

    static func name(keyCode: UInt32) -> String {
        let code = Int(keyCode)
        if let f = functionKeys[code] { return f }
        if let s = special[code] { return s }
        return translate(keyCode)?.uppercased() ?? "Key \(keyCode)"
    }

    /// What the key types on the current keyboard layout, without modifiers.
    private static func translate(_ keyCode: UInt32) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buffer -> String? in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            var dead: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &length, &chars)
            guard status == noErr, length > 0 else { return nil }
            let s = String(utf16CodeUnits: chars, count: length).trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }
    }
}
