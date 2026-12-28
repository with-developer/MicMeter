import AppKit
import CoreAudio
import QuartzCore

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
    /// One can differ from the target: the mics muted before the target changed stay muted.
    @Published private(set) var appMuted: [InputDevice] = []
    /// The shortcut the system refused to register, usually because another app uses it.
    @Published private(set) var failedHotKey: HotKey?
    /// While on, the shortcut is unregistered so the settings window can record any key,
    /// the current shortcut included.
    @Published var isRecordingHotKey = false {
        didSet {
            if isRecordingHotKey != oldValue { updateHotKey() }
            recordingProblem = nil
        }
    }
    /// Why the key pressed while recording cannot be the shortcut.
    @Published var recordingProblem: String?

    /// Called after every refresh, to redraw the menu bar item.
    var onChange: (() -> Void)?
    /// Called with the reason when the mic could not be muted or unmuted.
    var onFailure: ((String) -> Void)?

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

    /// On from muting with MicMeter until unmuting, here or elsewhere. While on, a device that
    /// becomes the target is muted too: earbuds that connect during a call take over as the
    /// default input, and would let the user be heard under a "muted" icon. A virtual device is
    /// left alone: it has no mic of its own, and muting it would silence what other apps record.
    private var isMuteOn = false
    /// The target last seen muted while the mute is on. If it is not muted any more, someone
    /// unmuted it elsewhere, unlike a new target, which was never muted.
    private var heldDevice: InputDevice?
    /// The target that the mute cannot hold, once the user is told so.
    private var liveTarget: Target?
    /// Until then, a mute that is gone was undone by sleep and not by the user. Devices can come
    /// back a few seconds after the Mac wakes.
    private var sleepUndoesMuteUntil: CFTimeInterval = 0
    private static let secondsToSettleAfterWaking: CFTimeInterval = 10
    private var isSettlingAfterSleep: Bool { CACurrentMediaTime() < sleepUndoesMuteUntil }
    private var hasReadDevices = false

    init(levelDevice: @escaping (_ inputs: [InputDevice]) -> InputDevice?) {
        self.levelDevice = levelDevice
    }

    /// Every muted device to name: those MicMeter muted, and the target if it is muted.
    var mutedDevices: [InputDevice] {
        var devices = appMuted
        if case .ready(let device, muted: true) = target, !devices.contains(device) {
            devices.insert(device, at: 0)
        }
        return devices
    }

    /// Whether the target is muted. Another muted device does not count: the icon must not say
    /// "muted" while the mic in use is live.
    var isMuted: Bool {
        if case .ready(_, muted: true) = target { true } else { false }
    }

    /// Reads the devices, settings and mute states again.
    func refresh() {
        let inputs = InputDevice.all()
        var target = resolveTarget(in: inputs)
        var unmuted = inputs.filter {
            mutedByApp.contains($0.uid) && InputDevice.isMuted($0.id) == false
        }
        if isMuteOn, isSettlingAfterSleep {
            unmuted.removeAll { InputDevice.setMuted($0.id, true) }
        }
        // A connected device that is not muted was unmuted elsewhere, or plugged back in
        // unmuted: if it is muted again later, that was not MicMeter.
        mutedByApp.subtract(unmuted.map(\.uid))
        if !hasReadDevices {
            hasReadDevices = true
            // Goes on with a mute from before a restart or a crash.
            if case .ready(let device, muted: true) = target { isMuteOn = mutedByApp.contains(device.uid) }
        }
        if isMuteOn, keepTargetMuted(target, in: inputs) {
            target = resolveTarget(in: inputs)
            if case .ready(let device, muted: true) = target { heldDevice = device }
        }
        let appMuted = inputs.filter { mutedByApp.contains($0.uid) && InputDevice.isMuted($0.id) == true }
        if inputs != self.inputs { self.inputs = inputs }
        if target != self.target { self.target = target }
        if appMuted != self.appMuted { self.appMuted = appMuted }

        updateListeners()
        updateHotKey()
        onChange?()
    }

    /// Mutes a target that just took over, or ends the mute if the target was unmuted elsewhere.
    /// Returns true if it muted the target, so that the state is read again.
    private func keepTargetMuted(_ target: Target, in inputs: [InputDevice]) -> Bool {
        if heldDevice != target.device { heldDevice = nil }
        if liveTarget != target { liveTarget = nil }
        switch target {
        case .ready(let device, muted: true):
            heldDevice = device
        case .ready(let device, muted: false):
            let wasHeld = heldDevice == device
            if wasHeld, !isSettlingAfterSleep {
                isMuteOn = false
                heldDevice = nil
                _ = unmute(inputs.filter { mutedByApp.contains($0.uid) })
            } else if device.isVirtual, !wasHeld {
                break
            } else if InputDevice.setMuted(device.id, true) {
                mutedByApp.insert(device.uid)
                return true
            } else {
                warnIfStillLive(target)
            }
        case .unsupported, .missing:
            warnIfStillLive(target)
        case .none:
            break
        }
        return false
    }

    /// Tells the user that the mic that took over cannot be muted, or that the muted one is gone.
    /// Waits first, because a Bluetooth mic can offer its mute a moment after it connects.
    private func warnIfStillLive(_ target: Target) {
        guard liveTarget == nil else { return }
        liveTarget = target
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            refresh()
            if isMuteOn, !isMuted, self.target == target { fail() }
        }
    }

    private func resolveTarget(in inputs: [InputDevice]) -> Target {
        let device: InputDevice
        if let uid = AppSettings.muteDeviceUID {
            guard let picked = InputDevice.find(uid, in: inputs) else {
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

    /// Mutes the target, or unmutes it if it is muted. If the mute could not follow the target,
    /// unmutes the mics it left behind. Returns false, after telling the user why, if it did nothing.
    @discardableResult
    func toggle() -> Bool {
        let wasMuted = isMuted
        refresh()
        // The icon showed a live mic, and reading the state again just muted it as asked.
        if !wasMuted, isMuted, isMuteOn { return true }
        let canMute = if case .ready = target { true } else { false }
        if isMuted || !appMuted.isEmpty && (isMuteOn || !canMute) {
            return setMuted(false)
        }
        isMuteOn = setMuted(true)
        return isMuteOn
    }

    /// Mutes the target, or unmutes it together with every device MicMeter muted.
    /// Returns false, after telling the user why, if that is not possible.
    @discardableResult
    func setMuted(_ muted: Bool) -> Bool {
        refresh()
        let done = muted ? muteTarget() : unmuteAll()
        refresh()
        if !done { fail() }
        return done
    }

    private func muteTarget() -> Bool {
        guard case .ready(let device, let isMuted) = target else { return false }
        if !isMuted {
            guard InputDevice.setMuted(device.id, true) else { return false }
            mutedByApp.insert(device.uid)
        }
        isMuteOn = true
        return true
    }

    private func unmuteAll() -> Bool {
        isMuteOn = false
        heldDevice = nil
        var devices = appMuted
        if case .ready(let device, muted: true) = target, !devices.contains(device) {
            devices.append(device)
        }
        return unmute(devices)
    }

    private func fail() {
        let reason =
            switch target {
            case .ready(let device, _), .unsupported(let device):
                String(localized: "\(device.name): This device can’t be muted.")
            case .missing: String(localized: "The device to mute isn’t connected")
            case .none: String(localized: "Couldn’t find a device to mute.")
            }
        NSSound.beep()
        onFailure?(reason)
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
        isMuteOn = false
        _ = unmute(InputDevice.all().filter {
            mutedByApp.contains($0.uid) && InputDevice.isMuted($0.id) == true
        })
    }

    /// Watches the mutes again after the audio service restarted and forgot the listeners.
    /// A mute that the restart undid was not undone by the user.
    func audioServiceRestarted() {
        listeners = [:]
        heldDevice = nil
        refresh()
    }

    func willSleep() {
        sleepUndoesMuteUntil = .infinity
    }

    func didWake() {
        sleepUndoesMuteUntil = CACurrentMediaTime() + Self.secondsToSettleAfterWaking
        // Once more near the end, for a mute that was refused or that was lost without a word.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.secondsToSettleAfterWaking - 1) {
            [weak self] in self?.refresh()
        }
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
