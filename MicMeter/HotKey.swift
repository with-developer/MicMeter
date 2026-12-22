import AppKit
import Carbon.HIToolbox

/// A key combination for a global shortcut: a virtual key code and modifier keys.
struct HotKey: Equatable {
    let keyCode: UInt32
    let modifiers: NSEvent.ModifierFlags

    /// Control-Option-Command-M. Option-Command-M alone is the system shortcut that minimizes
    /// all windows of the front app, which an exclusive global shortcut would block everywhere.
    static let defaultMute = HotKey(keyCode: UInt32(kVK_ANSI_M), modifiers: [.control, .option, .command])

    private static let usedModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    init(keyCode: UInt32, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection(Self.usedModifiers)
    }

    init(event: NSEvent) {
        self.init(keyCode: UInt32(event.keyCode), modifiers: event.modifierFlags)
    }

    /// Whether other apps can do without the key: a function key, or ⌃ or ⌘ with one more
    /// modifier. The rest would take keys like ⌘W, ⌃C or the letters typed with ⌥ from every app.
    var isFreeForGlobalUse: Bool {
        if Self.functionKeys[keyCode] != nil { return true }
        let count = [.control, .option, .shift, .command].filter(modifiers.contains).count
        return count >= 2 && !modifiers.isDisjoint(with: [.control, .command])
    }

    // MARK: Saving

    /// "keyCode:modifiers", as kept in UserDefaults.
    var savedValue: String { "\(keyCode):\(modifiers.rawValue)" }

    init?(savedValue: String) {
        let parts = savedValue.split(separator: ":")
        guard parts.count == 2, let code = UInt16(parts[0]), let flags = UInt(parts[1]) else {
            return nil
        }
        self.init(keyCode: UInt32(code), modifiers: NSEvent.ModifierFlags(rawValue: flags))
    }

    // MARK: Display

    /// Such as "⌥⌘M", in the usual macOS order.
    var displayString: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + keyName
    }

    /// The key as a menu item's keyEquivalent, so a menu shows the shortcut.
    var menuKeyEquivalent: String {
        if let special = Self.specialKeys[keyCode] { return special.equivalent }
        if let number = Self.functionKeys[keyCode] {
            return String(UnicodeScalar(NSF1FunctionKey + number - 1)!)
        }
        // No single character to show (such as Help): the menu shows no shortcut.
        return Self.character(for: keyCode)?.lowercased() ?? ""
    }

    private var keyName: String {
        if let special = Self.specialKeys[keyCode] { return special.name }
        if let number = Self.functionKeys[keyCode] { return "F\(number)" }
        return Self.character(for: keyCode)?.uppercased() ?? "#\(keyCode)"
    }

    /// The character a key types in the current ASCII-capable layout (such as ABC),
    /// so a Korean input source still shows "M".
    private static func character(for keyCode: UInt32) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
            let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        var deadKeys: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = data.withUnsafeBytes { bytes in
            UCKeyTranslate(
                bytes.baseAddress!.assumingMemoryBound(to: UCKeyboardLayout.self),
                UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars)
        }
        guard status == noErr, length > 0 else { return nil }
        let text = String(utf16CodeUnits: chars, count: length)
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    private static let functionKeys: [UInt32: Int] = [
        UInt32(kVK_F1): 1, UInt32(kVK_F2): 2, UInt32(kVK_F3): 3, UInt32(kVK_F4): 4,
        UInt32(kVK_F5): 5, UInt32(kVK_F6): 6, UInt32(kVK_F7): 7, UInt32(kVK_F8): 8,
        UInt32(kVK_F9): 9, UInt32(kVK_F10): 10, UInt32(kVK_F11): 11, UInt32(kVK_F12): 12,
        UInt32(kVK_F13): 13, UInt32(kVK_F14): 14, UInt32(kVK_F15): 15, UInt32(kVK_F16): 16,
        UInt32(kVK_F17): 17, UInt32(kVK_F18): 18, UInt32(kVK_F19): 19, UInt32(kVK_F20): 20,
    ]

    private static func function(_ key: Int) -> String { String(UnicodeScalar(key)!) }

    private static let specialKeys: [UInt32: (name: String, equivalent: String)] = [
        UInt32(kVK_Return): ("↩", "\r"),
        UInt32(kVK_Tab): ("⇥", "\t"),
        UInt32(kVK_Space): ("Space", " "),
        UInt32(kVK_Delete): ("⌫", "\u{8}"),
        UInt32(kVK_Escape): ("⎋", "\u{1b}"),
        UInt32(kVK_ForwardDelete): ("⌦", function(NSDeleteFunctionKey)),
        UInt32(kVK_LeftArrow): ("←", function(NSLeftArrowFunctionKey)),
        UInt32(kVK_RightArrow): ("→", function(NSRightArrowFunctionKey)),
        UInt32(kVK_UpArrow): ("↑", function(NSUpArrowFunctionKey)),
        UInt32(kVK_DownArrow): ("↓", function(NSDownArrowFunctionKey)),
        UInt32(kVK_Home): ("↖", function(NSHomeFunctionKey)),
        UInt32(kVK_End): ("↘", function(NSEndFunctionKey)),
        UInt32(kVK_PageUp): ("⇞", function(NSPageUpFunctionKey)),
        UInt32(kVK_PageDown): ("⇟", function(NSPageDownFunctionKey)),
    ]

    /// Modifiers in the form RegisterEventHotKey takes.
    fileprivate var carbonModifiers: UInt32 {
        var flags: UInt32 = 0
        if modifiers.contains(.control) { flags |= UInt32(controlKey) }
        if modifiers.contains(.option) { flags |= UInt32(optionKey) }
        if modifiers.contains(.shift) { flags |= UInt32(shiftKey) }
        if modifiers.contains(.command) { flags |= UInt32(cmdKey) }
        return flags
    }
}

/// One system-wide shortcut, registered with Carbon's RegisterEventHotKey. That works in the
/// App Sandbox and needs no Accessibility or Input Monitoring permission.
@MainActor
final class GlobalHotKey {
    private static let signature: OSType = 0x4D_4D_74_72  // "MMtr"

    private let action: () -> Void
    private var handler: EventHandlerRef?
    private var registered: EventHotKeyRef?

    init(action: @escaping () -> Void) {
        self.action = action
        var pressed = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard status == noErr, id.signature == GlobalHotKey.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
                // Carbon events are dispatched on the main thread.
                MainActor.assumeIsolated { hotKey.action() }
                return noErr
            }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    /// Replaces the registered shortcut with key, or removes it when key is nil.
    /// Returns false if the system refused, usually because another app already uses the key.
    func register(_ key: HotKey?) -> Bool {
        if let registered {
            UnregisterEventHotKey(registered)
            self.registered = nil
        }
        guard let key else { return true }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            key.keyCode, key.carbonModifiers, EventHotKeyID(signature: Self.signature, id: 1),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else { return false }
        registered = ref
        return true
    }
}
