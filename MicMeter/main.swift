import AVFoundation
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static let shared = AppDelegate()

    /// True once the menu bar item is up and the devices were read.
    private(set) var isStarted = false

    /// How fast the gauge falls, in dB per second.
    private static let decayPerSecond: Float = 23.5
    private static let holdSeconds: CFTimeInterval = 1
    private static let framesPerSecond = 20.0
    /// How long a device that did not open, or stopped sending, is left alone before it is
    /// opened again. Doubles each time it does not help, up to the longest.
    private static let firstRetrySeconds: CFTimeInterval = 5
    private static let longestRetrySeconds: CFTimeInterval = 60

    /// Made by `start()`, so a relaunched instance shows no second item while the old one quits.
    private lazy var statusItem = NSStatusBar.system.statusItem(withLength: 46)
    private let meter = MeterView()
    private let tap = LevelTap()
    private var device: InputDevice?
    private var frameTimer: Timer?
    private var lastTick = CACurrentMediaTime()
    private var lastInputAt = CACurrentMediaTime()
    private var retrySeconds = AppDelegate.firstRetrySeconds
    private var holdSetAt: CFTimeInterval = 0
    private(set) lazy var mute = MuteController { [weak self] inputs in self?.selectedDevice(in: inputs) }
    private let access = MicAccess()
    private lazy var settingsWindow = SettingsWindowController(mute: mute, access: access)
    private let notice = StatusNotice()
    private var deviceListeners: [PropertyListener?] = []
    /// The settings as last seen, to tell which change a UserDefaults notification brings.
    private var settings = AppSettings.snapshot
    private var terminationSignals: [DispatchSourceSignal] = []

    // For troubleshooting: launch with `--log-levels` to log the peak level every second.
    private let logLevels = CommandLine.arguments.contains("--log-levels")
    private var logPeakDB: Float = -.infinity
    private var logTicks = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        quitOnTerminationSignal()
        Relaunch.afterPreviousInstanceQuits(
            start: { [weak self] relaunched in
                self?.start()
                // A relaunch comes from the settings window, so show it again in the new language.
                if relaunched { self?.settingsWindow.show() }
            },
            lateQuit: { [weak self] in self?.mute.refresh() })
    }

    private func start() {
        if let button = statusItem.button {
            meter.frame = button.bounds
            meter.autoresizingMask = [.width, .height]
            meter.wantsLayer = true
            button.addSubview(meter)
        }
        meter.floorDB = Float(AppSettings.gaugeFloorDB)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        NSApp.mainMenu = makeMainMenu()

        watchDevices()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.mute.willSleep() }
        }
        workspace.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.mute.didWake()
                self?.devicesChanged()
            }
        }
        // Settings are only written (by the menu or the settings window); reacting to them
        // happens here, whichever place wrote them.
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            DispatchQueue.main.async { self?.settingsChanged() }
        }
        mute.onChange = { [weak self] in self?.updateStatusItem() }
        mute.onFailure = { [weak self] reason in
            guard let button = self?.statusItem.button else { return }
            self?.notice.show(reason, under: button)
        }
        mute.refresh()
        let watch = Timer(
            timeInterval: 2, target: self, selector: #selector(checkInput), userInfo: nil,
            repeats: true)
        watch.tolerance = 1
        RunLoop.main.add(watch, forMode: .common)

        checkInput()
        // Only a first launch finds the permission undecided.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { allowed in
                DispatchQueue.main.async {
                    self.checkInput()
                    // The window offers the permission again, which someone who just refused
                    // should not be asked.
                    if allowed { self.settingsWindow.show(showsHint: true) }
                }
            }
        }
        isStarted = true
    }

    /// Opening the app again while it runs, for someone who does not see the gauge.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        settingsWindow.show(showsHint: true)
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // On a relaunch the new instance takes over the muted mics, from the saved record.
        if !Relaunch.isHandingOver { mute.unmuteWhatAppMuted() }
    }

    /// Quits normally on SIGTERM (such as `killall MicMeter`), and on Ctrl-C or a closed
    /// terminal when run from one, so muted mics are still unmuted.
    private func quitOnTerminationSignal() {
        terminationSignals = [SIGTERM, SIGINT, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            return source
        }
    }

    // MARK: - Device connection

    private func watchDevices() {
        InputDevice.allowIdleSleep()
        deviceListeners = [
            InputDevice.onListChange { [weak self] in
                MainActor.assumeIsolated { self?.devicesChanged() }
            },
            InputDevice.onDefaultInputChange { [weak self] in
                MainActor.assumeIsolated { self?.devicesChanged() }
            },
            InputDevice.onServiceRestart { [weak self] in
                MainActor.assumeIsolated { self?.audioServiceRestarted() }
            },
        ]
    }

    private func audioServiceRestarted() {
        watchDevices()
        restart()
        mute.audioServiceRestarted()
    }

    /// Catches what no notification tells: a permission given in System Settings, a device that
    /// did not open at first, and one that stopped sending, such as after sleep.
    @objc private func checkInput() {
        let allowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let now = CACurrentMediaTime()
        if tap.takeHasInput() {
            lastInputAt = now
            retrySeconds = Self.firstRetrySeconds
        }
        if allowed != access.isAllowed {
            access.isAllowed = allowed
            retry()
        } else if now - lastInputAt > retrySeconds, isInputLost {
            retrySeconds = min(retrySeconds * 2, Self.longestRetrySeconds)
            retry()
        }
    }

    /// Whether to open an input that sends nothing. A silent Bluetooth mic may be in use by a
    /// phone, which opening it again could interrupt.
    private var isInputLost: Bool {
        if let device { !device.isBluetooth } else { wantedDevice() != nil }
    }

    /// The device picked in the menu, if it is connected.
    private func pickedDevice(in inputs: [InputDevice]) -> InputDevice? {
        AppSettings.inputDeviceUID.flatMap { InputDevice.find($0, in: inputs) }
    }

    /// The device picked in the menu, or the system default input while that is not connected.
    private func selectedDevice(in inputs: [InputDevice]) -> InputDevice? {
        pickedDevice(in: inputs) ?? InputDevice.defaultInput(in: inputs)
    }

    /// The device to read: the selected device, except that a Bluetooth default is skipped
    /// unless allowed in settings. One picked in the menu is always read.
    private func wantedDevice() -> InputDevice? {
        guard access.isAllowed else { return nil }
        let inputs = InputDevice.all()
        return pickedDevice(in: inputs)
            ?? (skipsBluetoothDefault(in: inputs) ? nil : InputDevice.defaultInput(in: inputs))
    }

    private func skipsBluetoothDefault(in inputs: [InputDevice]) -> Bool {
        pickedDevice(in: inputs) == nil && !AppSettings.openBluetoothDefault
            && InputDevice.defaultInput(in: inputs)?.isBluetooth == true
    }

    private func settingsChanged() {
        // The floor only redraws the gauge, so it is applied apart from the snapshot,
        // whose changes read the input again.
        meter.floorDB = Float(AppSettings.gaugeFloorDB)
        let new = AppSettings.snapshot
        guard new != settings else { return }
        settings = new
        devicesChanged()
    }

    private func devicesChanged() {
        defer { mute.refresh() }
        retrySeconds = Self.firstRetrySeconds
        if let device, let wanted = wantedDevice(), wanted.id == device.id, wanted.uid == device.uid {
            return
        }
        restart()
    }

    /// Restarts level reading on the wanted device.
    private func restart() {
        tap.stop()
        device = nil
        lastInputAt = CACurrentMediaTime()
        if let wanted = wantedDevice(), tap.start(device: wanted.id) {
            device = wanted
        }
        if let picked = pickedDevice(in: InputDevice.all()), AppSettings.inputDeviceName != picked.name {
            AppSettings.inputDeviceName = picked.name
        }

        meter.show(levelDB: -.infinity, holdDB: -.infinity)
        updateStatusItem()
        if logLevels {
            NSLog(
                "MicMeter: micAllowed=%d device=%@", access.isAllowed ? 1 : 0, device?.name ?? "none")
        }
    }

    private static let mutedImage: NSImage? = {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
        let image = NSImage(systemSymbolName: "mic.slash.fill", accessibilityDescription: String(localized: "Microphone muted"))?
            .withSymbolConfiguration(config)
        image?.isTemplate = false
        return image
    }()

    /// Shows the gauge, or an icon while the mic is muted or nothing is read. The icon for
    /// nothing read has no slash, which would look like a muted mic.
    private func updateStatusItem() {
        let muted = mute.isMuted
        meter.isHidden = device == nil || muted
        setFrameTimer(on: !meter.isHidden || logLevels)
        statusItem.button?.image =
            muted
            ? Self.mutedImage
            : device == nil
                ? NSImage(
                    systemSymbolName: "mic",
                    accessibilityDescription: String(localized: "Level meter off")) : nil

        var lines = [device.map { String(localized: "\($0.name) level") } ?? idleReason()]
        lines += mute.mutedDevices.map { String(localized: "Muted: \($0.name)") }
        statusItem.button?.toolTip = lines.joined(separator: "\n")
        statusItem.button?.setAccessibilityLabel((["MicMeter"] + lines).joined(separator: ", "))
    }

    /// Why no device is being read, for the tooltip.
    private func idleReason() -> String {
        if !access.isAllowed { return String(localized: "Microphone access needed") }
        let inputs = InputDevice.all()
        if skipsBluetoothDefault(in: inputs) {
            return String(
                localized: """
                    To see the level of Bluetooth earbuds, choose them in the menu \
                    or turn on “Show level for Bluetooth earbuds” in Settings
                    """)
        }
        if let device = selectedDevice(in: inputs) {
            return String(localized: "Couldn’t read the level of \(device.name)")
        }
        return String(localized: "No input device found")
    }

    // MARK: - Gauge updates

    /// The timer runs only while the gauge shows, to save power.
    private func setFrameTimer(on: Bool) {
        guard on != (frameTimer != nil) else { return }
        frameTimer?.invalidate()
        frameTimer = nil
        guard on else { return }
        lastTick = CACurrentMediaTime()
        _ = tap.takePeak()
        meter.show(levelDB: -.infinity, holdDB: -.infinity)
        let timer = Timer(
            timeInterval: 1 / Self.framesPerSecond, target: self, selector: #selector(tick),
            userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        let elapsed = Float(now - lastTick)
        lastTick = now
        guard device != nil else { return }

        let peak = tap.takePeak()
        let peakDB = peak > 0 ? 20 * log10(peak) : -Float.infinity
        let decay = Self.decayPerSecond * elapsed

        var level = max(peakDB, meter.levelDB - decay)
        if level < meter.floorDB { level = -.infinity }

        var hold = meter.holdDB
        if level >= hold {
            hold = level
            holdSetAt = now
        } else if now - holdSetAt > Self.holdSeconds {
            hold = max(level, hold - decay)
            if hold < meter.floorDB { hold = -.infinity }
        }

        meter.show(levelDB: level, holdDB: hold)

        if logLevels {
            logPeakDB = max(logPeakDB, peakDB)
            logTicks += 1
            if logTicks >= Int(Self.framesPerSecond) {
                NSLog("MicMeter: peak %.1f dBFS", logPeakDB)
                logPeakDB = -.infinity
                logTicks = 0
            }
        }
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        checkInput()
        mute.refresh()
        menu.removeAllItems()

        addMuteItems(to: menu)
        if access.isAllowed {
            menu.addItem(.sectionHeader(title: String(localized: "Show Level For")))
            let inputs = InputDevice.all()
            let picked = pickedDevice(in: inputs)
            let defaultName = InputDevice.defaultInput(in: inputs)?.name
            let follow = NSMenuItem(
                title: defaultName.map { String(localized: "System Default (\($0))") }
                    ?? String(localized: "System Default"),
                action: #selector(followSystemDefault), keyEquivalent: "")
            follow.target = self
            // A dash while the default input only stands in for the picked device.
            follow.state = AppSettings.inputDeviceUID == nil ? .on : picked == nil ? .mixed : .off
            menu.addItem(follow)
            if skipsBluetoothDefault(in: inputs) {
                addNote(String(localized: "To see the level of Bluetooth earbuds, choose them below"), to: menu)
            } else if device == nil {
                addNote(idleReason(), to: menu)
            }
            menu.addItem(.separator())
            for input in inputs {
                let item = NSMenuItem(
                    title: input.name, action: #selector(selectDevice(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = input.uid
                item.state = input == picked ? .on : .off
                menu.addItem(item)
            }
            if AppSettings.inputDeviceUID != nil, picked == nil, let name = AppSettings.inputDeviceName {
                let item = NSMenuItem(
                    title: String(localized: "\(name) (not connected)"), action: nil, keyEquivalent: "")
                item.state = .on
                menu.addItem(item)
            }
        } else {
            let item = NSMenuItem(
                title: String(localized: "Allow Microphone Access…"), action: #selector(openMicrophoneSettings),
                keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let settings = NSMenuItem(
            title: String(localized: "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(
            withTitle: String(localized: "Quit MicMeter"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    private func addNote(_ text: String, to menu: NSMenu) {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.indentationLevel = 1
        menu.addItem(item)
    }

    private func addMuteItems(to menu: NSMenu) {
        func note(_ text: String) { addNote(text, to: menu) }

        let toggle = NSMenuItem(title: String(localized: "Mute Microphone"), action: nil, keyEquivalent: "")
        if let key = AppSettings.muteHotKey, mute.failedHotKey == nil {
            toggle.keyEquivalent = key.menuKeyEquivalent
            toggle.keyEquivalentModifierMask = key.modifiers
        }
        menu.addItem(toggle)
        func names(_ devices: [InputDevice]) -> String { devices.map(\.name).joined(separator: ", ") }

        // The first item is for what the shortcut would do. It does what its title says even if
        // that changes while the menu is open. Unmuting covers every device MicMeter muted, so the
        // title names them all.
        let muted = mute.mutedDevices
        if mute.togglesOff {
            toggle.title = String(localized: "Unmute Microphone (\(names(muted)))")
            toggle.action = #selector(unmuteAll)
            toggle.target = self
        } else {
            switch mute.target {
            case .ready:
                toggle.title = String(localized: "Mute Microphone (\(names(mute.devicesToMute)))")
                toggle.action = #selector(muteAll)
                toggle.target = self
            case .unsupported(let device):
                toggle.title = String(localized: "Mute Microphone (\(device.name))")
            case .missing(let name):
                if let name { toggle.title = String(localized: "Mute Microphone (\(name))") }
            case .none:
                break
            }
        }
        for target in mute.targets {
            switch target {
            case .unsupported(let device):
                let isInTitle = !mute.togglesOff && target == mute.target
                note(
                    isInTitle
                        ? String(localized: "This device can’t be muted")
                        : String(localized: "\(device.name): This device can’t be muted."))
            case .missing: note(String(localized: "The device to mute isn’t connected"))
            case .none: note(String(localized: "No device to mute"))
            case .ready: break
            }
        }
        if !mute.togglesOff, !muted.isEmpty {
            let unmute = NSMenuItem(
                title: String(localized: "Unmute Microphone (\(names(muted)))"),
                action: #selector(unmuteAll), keyEquivalent: "")
            unmute.target = self
            menu.addItem(unmute)
        }
        if let failed = mute.failedHotKey {
            note(String(localized: "Shortcut \(failed.displayString) is in use by another app"))
        }
        menu.addItem(.separator())
    }

    /// Never shown for a menu bar app, but gives the settings window the usual ⌘, ⌘W and ⌘Q.
    private func makeMainMenu() -> NSMenu {
        let appMenu = NSMenu()
        let settings = NSMenuItem(
            title: String(localized: "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(
            withTitle: String(localized: "Quit MicMeter"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let fileMenu = NSMenu(title: String(localized: "File"))
        fileMenu.addItem(
            withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let mainMenu = NSMenu()
        for submenu in [appMenu, fileMenu] {
            let item = NSMenuItem()
            item.submenu = submenu
            mainMenu.addItem(item)
        }
        return mainMenu
    }

    // Picking the item already picked writes no change, so it restarts here instead:
    // that retries a device that failed to open.
    @objc private func selectDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        if AppSettings.inputDeviceUID == uid {
            retry()
        } else {
            AppSettings.inputDeviceUID = uid
            AppSettings.inputDeviceName = sender.title
        }
    }

    @objc private func followSystemDefault() {
        if AppSettings.inputDeviceUID == nil {
            retry()
        } else {
            AppSettings.inputDeviceUID = nil
        }
    }

    private func retry() {
        restart()
        mute.refresh()
    }

    @objc private func muteAll() {
        mute.setMuted(true)
    }

    @objc private func unmuteAll() {
        mute.setMuted(false)
    }

    @objc private func openSettings() {
        settingsWindow.show()
    }

    @objc private func openMicrophoneSettings() {
        MicAccess.openSystemSettings()
    }
}

// Top-level code runs on the main thread, but Swift 5 mode does not treat it as main-actor isolated.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.delegate = AppDelegate.shared
    app.setActivationPolicy(.accessory)
    app.run()
}
