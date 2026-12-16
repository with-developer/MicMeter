import Foundation

/// Values the app keeps in UserDefaults. Every key lives here.
enum AppSettings {
    enum Key {
        static let inputDeviceUID = "inputDeviceUID"
        static let openBluetoothDefault = "openBluetoothDefault"
    }

    private static var defaults: UserDefaults { .standard }

    /// The device picked in the menu, or nil to follow the system default input.
    static var inputDeviceUID: String? {
        get { defaults.string(forKey: Key.inputDeviceUID) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Key.inputDeviceUID)
            } else {
                defaults.removeObject(forKey: Key.inputDeviceUID)
            }
        }
    }

    /// Whether a Bluetooth system default input is read too. Off by default, because opening
    /// a Bluetooth mic switches headphones like AirPods to a low-quality call mode.
    static var openBluetoothDefault: Bool {
        get { defaults.bool(forKey: Key.openBluetoothDefault) }
        set { defaults.set(newValue, forKey: Key.openBluetoothDefault) }
    }
}
