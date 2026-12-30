import AppKit
import CoreAudio
import QuartzCore

/// Turns the input mute of the mic in use on and off, from the menu or a global shortcut,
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

    /// What the mute covers, never empty. The first is the device picked in settings, or else the
    /// one whose level is shown. In that case the system default input is second if it is another
    /// device: calls use it unless told otherwise, and the user would be heard under a "muted" icon.
    @Published private(set) var targets: [Target] = [.none]
    var target: Target { targets[0] }
    @Published private(set) var inputs: [InputDevice] = []
    /// Connected devices that MicMeter muted and that are still muted, the targets included.
    /// One can be no target: the mics muted before the targets changed stay muted.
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

    /// The first target unless settings pick another: the device picked in the menu, otherwise the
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
    /// becomes a target is muted too: earbuds that connect during a call take over as the
    /// default input, and would let the user be heard under a "muted" icon. A virtual device is
    /// left alone: it has no mic of its own, and muting it would silence what other apps record.
    private var isMuteOn = false {
        didSet {
            guard !isMuteOn else { return }
            heldDevices = []
            liveTargets = []
            toldTargets = []
        }
    }
    /// The targets last seen muted while the mute is on. If one is not muted any more, someone
    /// unmuted it elsewhere, unlike a new target, which was never muted.
    private var heldDevices: [InputDevice] = []
    /// The targets that the mute could not hold, tried once more after a wait.
    private var liveTargets: [Target] = []
    /// Those of them that the user was told about.
    private var toldTargets: [Target] = []
    /// Until then, a mute that is gone was undone by sleep and not by the user. Devices can come
    /// back a few seconds after the Mac wakes.
    private var sleepUndoesMuteUntil: CFTimeInterval = 0
    private static let secondsToSettleAfterWaking: CFTimeInterval = 10
    private var isSettlingAfterSleep: Bool { CACurrentMediaTime() < sleepUndoesMuteUntil }
    private var hasReadDevices = false

    init(levelDevice: @escaping (_ inputs: [InputDevice]) -> InputDevice?) {
        self.levelDevice = levelDevice
    }

    /// Every device that unmuting covers: those MicMeter muted, and the first target if it is
    /// muted. A default input that was muted elsewhere stays muted.
    var mutedDevices: [InputDevice] {
        var devices = appMuted
        if case .ready(let device, muted: true) = target, !devices.contains(device) {
            devices.insert(device, at: 0)
        }
        return devices
    }

    /// Whether every target is muted. The icon must not say "muted" while a mic in use is live.
    var isMuted: Bool {
        targets.allSatisfy { if case .ready(_, muted: true) = $0 { true } else { false } }
    }

    /// The live devices that muting covers. Empty if the first target cannot be muted.
    var devicesToMute: [InputDevice] {
        guard case .ready = target else { return [] }
        return targets.compactMap { if case .ready(let device, muted: false) = $0 { device } else { nil } }
    }

    /// Whether `toggle()` unmutes. While the mute is on, a target it could not mute does not
    /// change that, but a virtual one does: it was left alone on purpose, so the user can still
    /// mute it.
    var togglesOff: Bool {
        guard !mutedDevices.isEmpty else { return false }
        let toMute = devicesToMute
        return toMute.isEmpty || isMuteOn && !toMute.contains(where: \.isVirtual)
    }

    /// Reads the devices, settings and mute states again.
    func refresh() {
        let inputs = InputDevice.all()
        var targets = resolveTargets(in: inputs)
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
            if case .ready(_, muted: true) = targets[0] {
                isMuteOn = targets.contains { $0.device.map { mutedByApp.contains($0.uid) } ?? false }
            }
        }
        if isMuteOn, keepTargetsMuted(targets, in: inputs) {
            targets = resolveTargets(in: inputs)
            if isMuteOn { hold(targets) }
        }
        let appMuted = inputs.filter { mutedByApp.contains($0.uid) && InputDevice.isMuted($0.id) == true }
        if inputs != self.inputs { self.inputs = inputs }
        if targets != self.targets { self.targets = targets }
        if appMuted != self.appMuted { self.appMuted = appMuted }

        updateListeners()
        updateHotKey()
        onChange?()
    }

    /// Mutes the targets that just took over, or ends the mute if one was unmuted elsewhere.
    /// Returns true if it changed a mute, so that the state is read again.
    private func keepTargetsMuted(_ targets: [Target], in inputs: [InputDevice]) -> Bool {
        heldDevices.removeAll { held in !targets.contains { $0.device == held } }
        liveTargets.removeAll { !targets.contains($0) }
        toldTargets.removeAll { !targets.contains($0) }
        hold(targets)
        var changed = false
        for target in targets {
            switch target {
            case .ready(let device, muted: false):
                let wasHeld = heldDevices.contains(device)
                if wasHeld, !isSettlingAfterSleep {
                    isMuteOn = false
                    // The live targets too, as a mute set a moment ago can still be on its way.
                    let live = targets.compactMap { if case .ready(let device, muted: false) = $0 { device } else { nil } }
                    unmute(whatAppMuted(in: inputs) + live)
                    return true
                } else if device.isVirtual, !wasHeld {
                    break
                } else if InputDevice.setMuted(device.id, true) {
                    mutedByApp.insert(device.uid)
                    changed = true
                } else {
                    warnIfStillLive(target)
                }
            case .unsupported, .missing:
                warnIfStillLive(target)
            case .ready, .none:
                break
            }
        }
        return changed
    }

    /// Remembers the targets that are muted.
    private func hold(_ targets: [Target]) {
        for case .ready(let device, muted: true) in targets where !heldDevices.contains(device) {
            heldDevices.append(device)
        }
    }

    /// Tells the user that a mic that took over cannot be muted, or that the muted one is gone.
    /// Waits first, because a Bluetooth mic can offer its mute a moment after it connects.
    private func warnIfStillLive(_ target: Target) {
        guard !liveTargets.contains(target) else { return }
        liveTargets.append(target)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            refresh()
            if isMuteOn, targets.contains(target), !toldTargets.contains(target) {
                toldTargets.append(target)
                fail(target)
            }
        }
    }

    private func resolveTargets(in inputs: [InputDevice]) -> [Target] {
        if let uid = AppSettings.muteDeviceUID {
            guard let picked = InputDevice.find(uid, in: inputs) else {
                return [.missing(name: AppSettings.muteDeviceName)]
            }
            return [state(of: picked)]
        }
        guard let shown = levelDevice(inputs) else { return [.none] }
        var devices = [shown]
        if let input = InputDevice.defaultInput(in: inputs), input != shown, !input.isVirtual {
            devices.append(input)
        }
        return devices.map(state)
    }

    private func state(of device: InputDevice) -> Target {
        guard let muted = InputDevice.isMuted(device.id) else { return .unsupported(device) }
        return .ready(device, muted: muted)
    }

    // MARK: - Muting

    /// Mutes the targets, or unmutes them if they are muted. If the mute could not follow a new
    /// target, unmutes the mics it left behind. Returns false, after telling the user why, if it
    /// did nothing.
    @discardableResult
    func toggle() -> Bool {
        let wasMuted = isMuted
        refresh()
        // The icon showed a live mic, and reading the state again just muted it as asked.
        if !wasMuted, isMuted, isMuteOn { return true }
        return setMuted(!togglesOff)
    }

    /// Mutes the targets, or unmutes the first one together with every device MicMeter muted.
    /// Returns false, after telling the user why, if that is not possible.
    @discardableResult
    func setMuted(_ muted: Bool) -> Bool {
        refresh()
        let done: Bool
        var failed: Target?
        if muted {
            isMuteOn = muteTarget()
            done = isMuteOn
            // A default input that cannot be muted is told right away. The wait before the second
            // try is for a mic that just connected.
            failed = done ? targets.first { if case .unsupported = $0 { true } else { false } } : target
            if isMuteOn, let failed { toldTargets.append(failed) }
        } else {
            failed = unmuteAll().map { .unsupported($0) }
            done = failed == nil
        }
        refresh()
        if let failed { fail(failed) }
        return done
    }

    /// Mutes the first target. The refresh that follows mutes the other one with it.
    private func muteTarget() -> Bool {
        guard case .ready(let device, let isMuted) = target else { return false }
        if !isMuted {
            guard InputDevice.setMuted(device.id, true) else { return false }
            mutedByApp.insert(device.uid)
        }
        return true
    }

    /// Returns the device that refused, if any.
    private func unmuteAll() -> InputDevice? {
        isMuteOn = false
        var devices = whatAppMuted(in: inputs)
        if case .ready(let device, muted: true) = target, !devices.contains(device) {
            devices.append(device)
        }
        return unmute(devices)
    }

    private func fail(_ target: Target) {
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

    /// Unmutes the devices and forgets that MicMeter muted them. Returns one that refused, if any.
    @discardableResult
    private func unmute(_ devices: [InputDevice]) -> InputDevice? {
        var refused: InputDevice?
        for device in devices {
            if InputDevice.setMuted(device.id, false) {
                mutedByApp.remove(device.uid)
            } else {
                refused = device
            }
        }
        return refused
    }

    /// The connected devices that MicMeter muted, one that does not read as muted yet included.
    private func whatAppMuted(in inputs: [InputDevice]) -> [InputDevice] {
        inputs.filter { mutedByApp.contains($0.uid) && InputDevice.isMuted($0.id) != nil }
    }

    /// Unmutes the devices MicMeter muted, for when the app quits. A device that is not
    /// connected stays recorded, to be shown and unmuted once it is back.
    func unmuteWhatAppMuted() {
        isMuteOn = false
        unmute(whatAppMuted(in: InputDevice.all()))
    }

    /// Watches the mutes again after the audio service restarted and forgot the listeners.
    /// A mute that the restart undid was not undone by the user.
    func audioServiceRestarted() {
        listeners = [:]
        heldDevices = []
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

    /// Watches the targets and the devices MicMeter muted, to follow changes made elsewhere.
    private func updateListeners() {
        var watched = Set(inputs.filter { mutedByApp.contains($0.uid) }.map(\.id))
        for case .ready(let device, _) in targets { watched.insert(device.id) }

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
