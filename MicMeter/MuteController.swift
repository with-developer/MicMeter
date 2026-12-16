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
    /// Devices other than the target that MicMeter muted and that are still muted,
    /// such as the previous target after the device whose level is shown changed.
    @Published private(set) var otherMuted: [InputDevice] = []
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
    private var mutedByApp: Set<String> = []
    private var listeners: [AudioDeviceID: PropertyListener] = [:]

    init(levelDevice: @escaping (_ inputs: [InputDevice]) -> InputDevice?) {
        self.levelDevice = levelDevice
    }

    var isMuted: Bool {
        if case .ready(_, muted: true) = target { return true }
        return false
    }

    /// Reads the devices, settings and mute states again.
    func refresh() {
        let inputs = InputDevice.all()
        let target = resolveTarget(in: inputs)
        let otherMuted = inputs.filter {
            mutedByApp.contains($0.uid) && $0.uid != target.device?.uid
                && InputDevice.isMuted($0.id) == true
        }
        if inputs != self.inputs { self.inputs = inputs }
        if target != self.target { self.target = target }
        if otherMuted != self.otherMuted { self.otherMuted = otherMuted }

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

    /// Mutes the target, or unmutes it if it is muted. Beeps if that is not possible.
    func toggle() {
        refresh()
        guard case .ready(let device, let muted) = target else {
            NSSound.beep()
            return
        }
        setMuted(device, !muted)
    }

    func unmute(uid: String) {
        guard let device = inputs.first(where: { $0.uid == uid }) else { return }
        setMuted(device, false)
    }

    private func setMuted(_ device: InputDevice, _ muted: Bool) {
        guard InputDevice.setMuted(device.id, muted) else {
            NSSound.beep()
            refresh()
            return
        }
        if muted {
            mutedByApp.insert(device.uid)
        } else {
            mutedByApp.remove(device.uid)
        }
        refresh()
    }

    /// Unmutes the devices MicMeter muted, for when the app quits.
    func unmuteWhatAppMuted() {
        for device in InputDevice.all()
        where mutedByApp.contains(device.uid) && InputDevice.isMuted(device.id) == true {
            _ = InputDevice.setMuted(device.id, false)
        }
        mutedByApp.removeAll()
    }

    /// Watches the target and the devices MicMeter muted, to follow changes made elsewhere.
    private func updateListeners() {
        var watched = Set(inputs.filter { mutedByApp.contains($0.uid) }.map(\.id))
        if case .ready(let device, _) = target { watched.insert(device.id) }

        listeners = listeners.filter { watched.contains($0.key) }
        for id in watched where listeners[id] == nil {
            listeners[id] = InputDevice.onMuteChange(id) { [weak self] in
                MainActor.assumeIsolated { self?.muteChangedElsewhere(id) }
            }
        }
    }

    private func muteChangedElsewhere(_ id: AudioDeviceID) {
        // Unmuted elsewhere: if it is muted again later, that was not MicMeter.
        if InputDevice.isMuted(id) == false, let device = inputs.first(where: { $0.id == id }) {
            mutedByApp.remove(device.uid)
        }
        refresh()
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
