import Foundation

/// Values the app keeps in UserDefaults. Every key lives here.
enum AppSettings {
    enum Key {
        static let inputDeviceUID = "inputDeviceUID"
        static let openBluetoothDefault = "openBluetoothDefault"
        static let muteDeviceUID = "muteDeviceUID"
        static let muteDeviceName = "muteDeviceName"
        static let muteHotKey = "muteHotKey"
        static let mutedByAppUIDs = "mutedByAppUIDs"
    }

    /// The values the app reacts to. Comparing two copies tells whether any of them changed.
    struct Snapshot: Equatable {
        let inputDeviceUID: String?
        let openBluetoothDefault: Bool
        let muteDeviceUID: String?
        let muteHotKey: HotKey?
    }

    static var snapshot: Snapshot {
        Snapshot(
            inputDeviceUID: inputDeviceUID, openBluetoothDefault: openBluetoothDefault,
            muteDeviceUID: muteDeviceUID, muteHotKey: muteHotKey)
    }

    private static var defaults: UserDefaults { .standard }

    /// The device picked in the menu, or nil to follow the system default input.
    static var inputDeviceUID: String? {
        get { defaults.string(forKey: Key.inputDeviceUID) }
        set { setOrRemove(newValue, Key.inputDeviceUID) }
    }

    /// Whether a Bluetooth system default input is read too. Off by default, because opening
    /// a Bluetooth mic switches headphones like AirPods to a low-quality call mode.
    static var openBluetoothDefault: Bool {
        get { defaults.bool(forKey: Key.openBluetoothDefault) }
        set { defaults.set(newValue, forKey: Key.openBluetoothDefault) }
    }

    /// The device the mute shortcut turns off, or nil for the device whose level is shown.
    static var muteDeviceUID: String? {
        get { defaults.string(forKey: Key.muteDeviceUID) }
        set { setOrRemove(newValue, Key.muteDeviceUID) }
    }

    /// The name of muteDeviceUID when it was picked, to name it while it is not connected.
    static var muteDeviceName: String? {
        get { defaults.string(forKey: Key.muteDeviceName) }
        set { setOrRemove(newValue, Key.muteDeviceName) }
    }

    /// Saved as HotKey.savedValue, or as "" when the shortcut is turned off.
    static let defaultMuteHotKeyValue = HotKey.defaultMute.savedValue

    /// The global shortcut that turns the mute on and off, or nil when it is turned off.
    static var muteHotKey: HotKey? {
        get { HotKey(savedValue: defaults.string(forKey: Key.muteHotKey) ?? defaultMuteHotKeyValue) }
        set { defaults.set(newValue?.savedValue ?? "", forKey: Key.muteHotKey) }
    }

    /// The devices MicMeter muted and has not unmuted yet, by UID. Kept across launches so
    /// a crash or a forced quit does not lose them. Not a setting: the snapshot leaves it out.
    static var mutedByAppUIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.mutedByAppUIDs) ?? []) }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Key.mutedByAppUIDs)
            } else {
                defaults.set(newValue.sorted(), forKey: Key.mutedByAppUIDs)
            }
        }
    }

    private static func setOrRemove(_ value: String?, _ key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
