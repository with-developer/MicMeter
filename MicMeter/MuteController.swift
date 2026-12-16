import AppKit
import CoreAudio

/// Turns the input mute of one device on and off, from the menu or a global shortcut,
/// and follows mute changes made elsewhere (System Settings, other apps).
@MainActor
final class MuteController: ObservableObject {
    enum Target: Equatable {
        /// No device to mute: none is connected, or the device picked in the menu is missing.
        case none
        /// The device picked in settings is not connected. Holds the name it had when picked.
        case missing(name: String?)
        /// The device has no input mute that can be changed.
        case unsupported(InputDevice)
        case ready(InputDevice, muted: Bool)

        var device: InputDevice? {
            switch self {
            case .unsupported(let device), .ready(let device, _): device
            case .none, .missing: nil
            }
        }
    }

    @Published private(set) var target: Target = .none
    @Published private(set) var inputs: [InputDevice] = []
    /// Connected devices that MicMeter muted and that are still muted, the target included.
    /// One can differ from the target, such as the previous target after the device whose
    /// level is shown changed, or a device muted before the app last quit without unmuting.
    @Published private(set) var appMuted: [InputDevice] = []
    /// The shortcut the system refused to register, usually because another app uses it.
    @Published private(set) var failedHotKey: HotKey?
    /// While on, the shortcut is unregistered so the settings window can record any key,
    /// the current shortcut included.
    @Published var isRecordingHotKey = false {
        didSet { if isRecordingHotKey != oldValue { updateHotKey() } }
    }

    /// Called after every refresh, to redraw the menu bar item.
    var onChange: (() -> Void)?

    /// The target unless settings pick another: the device picked in the menu, otherwise the
    /// system default input. A Bluetooth default counts even while its level is not read, since
    /// it is the mic being talked into, and changing its mute does not open it.
    private let levelDevice: (_ inputs: [InputDevice]) -> InputDevice?
    private lazy var hotKey = GlobalHotKey { [weak self] in self?.toggle() }
    /// What was last passed to the hot key (nil inside: turned off), or nil before the first time.
    private var appliedHotKey: HotKey??
    /// Devices MicMeter muted, by UID. They are unmuted when the app quits, so quitting never
    /// leaves a mic silent. A device the user muted some other way is not in here.
    /// Saved, so that after a crash or a forced quit the next launch still knows them.
    private var mutedByApp = AppSettings.mutedByAppUIDs {
        didSet { if mutedByApp != oldValue { AppSettings.mutedByAppUIDs = mutedByApp } }
    }
    private var listeners: [AudioDeviceID: PropertyListener] = [:]

    init(levelDevice: @escaping (_ inputs: [InputDevice]) -> InputDevice?) {
        self.levelDevice = levelDevice
    }

    /// The muted devices to show: those MicMeter muted, and the target if it is muted.
    var mutedDevices: [InputDevice] {
        var devices = appMuted
        if case .ready(let device, muted: true) = target, !devices.contains(device) {
            devices.insert(device, at: 0)
        }
        return devices
    }

    var isMuted: Bool { !mutedDevices.isEmpty }

    /// Reads the devices, settings and mute states again.
    func refresh() {
        let inputs = InputDevice.all()
        let target = resolveTarget(in: inputs)
        // A connected device that is not muted was unmuted elsewhere, or plugged back in
        // unmuted: if it is muted again later, that was not MicMeter.
        mutedByApp.subtract(
            inputs.filter { mutedByApp.contains($0.uid) && InputDevice.isMuted($0.id) != true }
                .map(\.uid))
        let appMuted = inputs.filter { mutedByApp.contains($0.uid) }
        if inputs != self.inputs { self.inputs = inputs }
        if target != self.target { self.target = target }
        if appMuted != self.appMuted { self.appMuted = appMuted }

        updateListeners()
        updateHotKey()
        onChange?()
    }

    private func resolveTarget(in inputs: [InputDevice]) -> Target {
        let device: InputDevice
        if let uid = AppSettings.muteDeviceUID {
            guard let picked = inputs.first(where: { $0.uid == uid }) else {
                return .missing(name: AppSettings.muteDeviceName)
            }
            device = picked
        } else {
            guard let shown = levelDevice(inputs) else { return .none }
            device = shown
        }
        guard let muted = InputDevice.isMuted(device.id) else { return .unsupported(device) }
        return .ready(device, muted: muted)
    }

    // MARK: - Muting

    /// Unmutes every device MicMeter muted, if there is one, even when it is not the target,
    /// so the key never mutes a second mic while the first is still silent. Otherwise mutes
    /// the target, or unmutes it if it was muted elsewhere. Beeps if that is not possible.
    func toggle() {
        refresh()
        if !appMuted.isEmpty {
            if !unmute(appMuted) { NSSound.beep() }
            refresh()
            return
        }
        guard case .ready(let device, let muted) = target else {
            NSSound.beep()
            return
        }
        if InputDevice.setMuted(device.id, !muted) {
            if !muted { mutedByApp.insert(device.uid) }
        } else {
            NSSound.beep()
        }
        refresh()
    }

    /// Unmutes the devices and forgets that MicMeter muted them. False if one failed.
    private func unmute(_ devices: [InputDevice]) -> Bool {
        var unmutedAll = true
        for device in devices {
            if InputDevice.setMuted(device.id, false) {
                mutedByApp.remove(device.uid)
            } else {
                unmutedAll = false
            }
        }
        return unmutedAll
    }

    /// Unmutes the devices MicMeter muted, for when the app quits. A device that is not
    /// connected stays recorded, to be shown and unmuted once it is back.
    func unmuteWhatAppMuted() {
        _ = unmute(InputDevice.all().filter {
            mutedByApp.contains($0.uid) && InputDevice.isMuted($0.id) == true
        })
    }

    /// Watches the target and the devices MicMeter muted, to follow changes made elsewhere.
    private func updateListeners() {
        var watched = Set(inputs.filter { mutedByApp.contains($0.uid) }.map(\.id))
        if case .ready(let device, _) = target { watched.insert(device.id) }

        listeners = listeners.filter { watched.contains($0.key) }
        for id in watched where listeners[id] == nil {
            listeners[id] = InputDevice.onMuteChange(id) { [weak self] in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    // MARK: - Shortcut

    private func updateHotKey() {
        let wanted = isRecordingHotKey ? nil : AppSettings.muteHotKey
        // A refused key is tried again on each refresh, in case the other app let it go.
        if let applied = appliedHotKey, applied == wanted, failedHotKey == nil { return }
        let registered = hotKey.register(wanted)
        appliedHotKey = .some(wanted)
        let failed = registered ? nil : wanted
        if failed != failedHotKey { failedHotKey = failed }
    }
}
