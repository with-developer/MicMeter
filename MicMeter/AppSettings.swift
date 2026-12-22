import Foundation

/// Values the app keeps in UserDefaults. Every key lives here.
enum AppSettings {
    enum Key {
        static let inputDeviceUID = "inputDeviceUID"
        static let inputDeviceName = "inputDeviceName"
        static let openBluetoothDefault = "openBluetoothDefault"
        static let gaugeFloorDB = "gaugeFloorDB"
        static let muteDeviceUID = "muteDeviceUID"
        static let muteDeviceName = "muteDeviceName"
        static let muteHotKey = "muteHotKey"
        static let mutedByAppUIDs = "mutedByAppUIDs"
        /// The system's own key, read at launch: the languages to use, in order. In the app's
        /// domain it overrides the system list, as the per-app language in System Settings does.
        static let appleLanguages = "AppleLanguages"
        static let relaunchFromPID = "relaunchFromPID"
    }

    /// The values the app reacts to by reading the input again. Comparing two copies tells
    /// whether any of them changed. The gauge floor is left out: it only redraws the gauge.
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

    /// The name of inputDeviceUID, to name it while it is not connected.
    static var inputDeviceName: String? {
        get { defaults.string(forKey: Key.inputDeviceName) }
        set { setOrRemove(newValue, Key.inputDeviceName) }
    }

    /// Whether a Bluetooth system default input is read too. Off by default, because opening
    /// a Bluetooth mic switches headphones like AirPods to a low-quality call mode.
    static var openBluetoothDefault: Bool {
        get { defaults.bool(forKey: Key.openBluetoothDefault) }
        set { defaults.set(newValue, forKey: Key.openBluetoothDefault) }
    }

    /// The gauge floors offered in settings, in dBFS, lowest first.
    static let gaugeFloorChoices = [-60, -50, -40]
    static let defaultGaugeFloorDB = -60

    /// Where the gauge starts, in dBFS; the top stays at 0 dBFS. A higher floor keeps the
    /// steady noise of a noisy mic, such as a MacBook's built-in one, off the gauge.
    static var gaugeFloorDB: Int {
        get {
            let saved = defaults.integer(forKey: Key.gaugeFloorDB)
            return gaugeFloorChoices.contains(saved) ? saved : defaultGaugeFloorDB
        }
        set { defaults.set(newValue, forKey: Key.gaugeFloorDB) }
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

    /// The language picked in settings, or nil to follow the system. Read from the app's own
    /// domain only: the same key in the global domain is the system's language list.
    /// A change shows after the next launch.
    static var appLanguage: String? {
        get {
            let domain = Bundle.main.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0) }
            return (domain?[Key.appleLanguages] as? [String])?.first
        }
        set { setOrRemove(newValue.map { [$0] }, Key.appleLanguages) }
    }

    /// Set by an instance that is relaunching itself, so the new instance waits for it to quit.
    /// Not a setting: the snapshot leaves it out.
    static var relaunchFromPID: pid_t? {
        get { (defaults.object(forKey: Key.relaunchFromPID) as? Int).map { pid_t($0) } }
        set { setOrRemove(newValue.map { Int($0) }, Key.relaunchFromPID) }
    }

    private static func setOrRemove(_ value: Any?, _ key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
