import AVFoundation
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// How fast the gauge falls, in dB per second.
    private static let decayPerSecond: Float = 23.5
    private static let holdSeconds: CFTimeInterval = 1

    /// Made by `start()`, so a relaunched instance shows no second item while the old one quits.
    private lazy var statusItem = NSStatusBar.system.statusItem(withLength: 46)
    private let meter = MeterView()
    private let tap = LevelTap()
    private var device: InputDevice?
    private var micAllowed = false
    private var lastTick = CACurrentMediaTime()
    private var holdSetAt: CFTimeInterval = 0
    private lazy var mute = MuteController { [weak self] inputs in self?.selectedDevice(in: inputs) }
    private lazy var settingsWindow = SettingsWindowController(mute: mute)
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
            button.addSubview(meter)
        }
        meter.floorDB = Float(AppSettings.gaugeFloorDB)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        NSApp.mainMenu = makeMainMenu()

        InputDevice.onListChange { [weak self] in
            MainActor.assumeIsolated { self?.devicesChanged() }
        }
        InputDevice.onDefaultInputChange { [weak self] in
            MainActor.assumeIsolated { self?.devicesChanged() }
        }
        // Settings are only written (by the menu or the settings window); reacting to them
        // happens here, whichever place wrote them.
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            DispatchQueue.main.async { self?.settingsChanged() }
        }
        mute.onChange = { [weak self] in self?.updateStatusItem() }
        mute.refresh()
        let timer = Timer(
            timeInterval: 1.0 / 30, target: self, selector: #selector(tick), userInfo: nil,
            repeats: true)
        RunLoop.main.add(timer, forMode: .common)

        checkPermission()
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async { self.checkPermission() }
            }
        }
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

    private func checkPermission() {
        let allowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if allowed != micAllowed || device == nil {
            micAllowed = allowed
            restart()
        }
    }

    /// The system default input, if it is a connected input device.
    private func defaultDevice(in inputs: [InputDevice]) -> InputDevice? {
        guard let id = InputDevice.defaultInputID() else { return nil }
        return inputs.first { $0.id == id }
    }

    /// The device picked in the menu, otherwise the system default input.
    private func selectedDevice(in inputs: [InputDevice]) -> InputDevice? {
        if let uid = AppSettings.inputDeviceUID { return inputs.first { $0.uid == uid } }
        return defaultDevice(in: inputs)
    }

    /// The device to read: the selected device, except that a Bluetooth default is skipped
    /// unless allowed in settings. One picked in the menu is always read.
    private func wantedDevice() -> InputDevice? {
        guard let device = selectedDevice(in: InputDevice.all()) else { return nil }
        if AppSettings.inputDeviceUID == nil, device.isBluetooth, !AppSettings.openBluetoothDefault {
            return nil
        }
        return device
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
        if let device, let wanted = wantedDevice(), wanted.id == device.id, wanted.uid == device.uid {
            return
        }
        restart()
    }

    /// Restarts level reading on the wanted device.
    private func restart() {
        tap.stop()
        device = nil
        if micAllowed, let wanted = wantedDevice(), tap.start(device: wanted.id) {
            device = wanted
        }

        meter.levelDB = -.infinity
        meter.holdDB = -.infinity
        updateStatusItem()
        if logLevels {
            NSLog("MicMeter: micAllowed=%d device=%@", micAllowed ? 1 : 0, device?.name ?? "none")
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

    /// Shows the gauge, or an icon while nothing is read or while a mic is muted: the target,
    /// or any device MicMeter muted, so a mic left silent after the target changed is not missed.
    private func updateStatusItem() {
        let muted = mute.isMuted
        meter.isHidden = device == nil || muted
        statusItem.button?.image =
            muted
            ? Self.mutedImage
            : device == nil
                ? NSImage(
                    systemSymbolName: "mic.slash",
                    accessibilityDescription: String(localized: "Level meter off")) : nil

        var lines = [device.map { String(localized: "\($0.name) level") } ?? idleReason()]
        lines += mute.mutedDevices.map { String(localized: "Muted: \($0.name)") }
        statusItem.button?.toolTip = lines.joined(separator: "\n")
    }

    /// Why no device is being read, for the tooltip.
    private func idleReason() -> String {
        if !micAllowed { return String(localized: "Microphone access needed") }
        if AppSettings.inputDeviceUID == nil, !AppSettings.openBluetoothDefault,
            defaultDevice(in: InputDevice.all())?.isBluetooth == true
        {
            return String(
                localized: """
                    To see the level of Bluetooth earbuds, choose them in the menu \
                    or turn on “Show level for Bluetooth earbuds” in Settings
                    """)
        }
        return String(localized: "No input device found")
    }

    // MARK: - Gauge updates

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

        meter.levelDB = level
        meter.holdDB = hold

        if logLevels {
            logPeakDB = max(logPeakDB, peakDB)
            logTicks += 1
            if logTicks >= 30 {
                NSLog("MicMeter: peak %.1f dBFS", logPeakDB)
                logPeakDB = -.infinity
                logTicks = 0
            }
        }
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        checkPermission()
        mute.refresh()
        menu.removeAllItems()

        addMuteItems(to: menu)
        if micAllowed {
            menu.addItem(.sectionHeader(title: String(localized: "Show Level For")))
            let inputs = InputDevice.all()
            let defaultName = defaultDevice(in: inputs)?.name
            let follow = NSMenuItem(
                title: defaultName.map { String(localized: "System Default (\($0))") }
                    ?? String(localized: "System Default"),
                action: #selector(followSystemDefault), keyEquivalent: "")
            follow.target = self
            follow.state = AppSettings.inputDeviceUID == nil ? .on : .off
            menu.addItem(follow)
            menu.addItem(.separator())
            for input in inputs {
                let item = NSMenuItem(
                    title: input.name, action: #selector(selectDevice(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = input.uid
                item.state = input.uid == AppSettings.inputDeviceUID ? .on : .off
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

    private func addMuteItems(to menu: NSMenu) {
        func note(_ text: String) {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.indentationLevel = 1
            menu.addItem(item)
        }

        let toggle = NSMenuItem(title: String(localized: "Mute Microphone"), action: nil, keyEquivalent: "")
        if let key = AppSettings.muteHotKey, mute.failedHotKey == nil {
            toggle.keyEquivalent = key.menuKeyEquivalent
            toggle.keyEquivalentModifierMask = key.modifiers
        }
        menu.addItem(toggle)
        // The item does what the shortcut does: unmute what MicMeter muted first.
        if !mute.appMuted.isEmpty {
            let names = mute.appMuted.map(\.name).joined(separator: ", ")
            toggle.title = String(localized: "Unmute Microphone (\(names))")
            toggle.action = #selector(toggleMute)
            toggle.target = self
        } else {
            switch mute.target {
            case .ready(let device, let muted):
                toggle.title =
                    muted
                    ? String(localized: "Unmute Microphone (\(device.name))")
                    : String(localized: "Mute Microphone (\(device.name))")
                toggle.action = #selector(toggleMute)
                toggle.target = self
            case .unsupported(let device):
                toggle.title = String(localized: "Mute Microphone (\(device.name))")
                note(String(localized: "This device can’t be muted"))
            case .missing(let name):
                if let name { toggle.title = String(localized: "Mute Microphone (\(name))") }
                note(String(localized: "The device to mute isn’t connected"))
            case .none:
                note(String(localized: "No device to mute"))
            }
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

    @objc private func toggleMute() {
        mute.toggle()
    }

    @objc private func openSettings() {
        settingsWindow.show()
    }

    @objc private func openMicrophoneSettings() {
        let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        NSWorkspace.shared.open(url)
    }
}

// Top-level code runs on the main thread, but Swift 5 mode does not treat it as main-actor isolated.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
