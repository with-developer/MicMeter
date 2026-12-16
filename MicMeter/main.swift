import AVFoundation
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// How fast the gauge falls, in dB per second.
    private static let decayPerSecond: Float = 23.5
    private static let holdSeconds: CFTimeInterval = 1

    private let statusItem = NSStatusBar.system.statusItem(withLength: 46)
    private let meter = MeterView()
    private let tap = LevelTap()
    private var device: InputDevice?
    private var micAllowed = false
    private var lastTick = CACurrentMediaTime()
    private var holdSetAt: CFTimeInterval = 0
    private lazy var settingsWindow = SettingsWindowController { [weak self] in self?.devicesChanged() }

    // For troubleshooting: launch with `--log-levels` to log the peak level every second.
    private let logLevels = CommandLine.arguments.contains("--log-levels")
    private var logPeakDB: Float = -.infinity
    private var logTicks = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let button = statusItem.button {
            meter.frame = button.bounds
            meter.autoresizingMask = [.width, .height]
            button.addSubview(meter)
        }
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

    /// The device to read: the one picked in the menu, otherwise the system default input.
    /// A Bluetooth default is skipped unless allowed in settings; one picked in the menu is always read.
    private func wantedDevice() -> InputDevice? {
        let inputs = InputDevice.all()
        if let uid = AppSettings.inputDeviceUID { return inputs.first { $0.uid == uid } }
        guard let device = defaultDevice(in: inputs),
            !device.isBluetooth || AppSettings.openBluetoothDefault
        else { return nil }
        return device
    }

    private func devicesChanged() {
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
        meter.isHidden = device == nil
        statusItem.button?.image =
            device == nil
            ? NSImage(systemSymbolName: "mic.slash", accessibilityDescription: "음량 표시 꺼짐") : nil
        statusItem.button?.toolTip = device.map { "\($0.name) 음량" } ?? idleReason()
        if logLevels {
            NSLog("MicMeter: micAllowed=%d device=%@", micAllowed ? 1 : 0, device?.name ?? "none")
        }
    }

    /// Why no device is being read, for the tooltip.
    private func idleReason() -> String {
        if !micAllowed { return "마이크 권한이 필요합니다" }
        if AppSettings.inputDeviceUID == nil, !AppSettings.openBluetoothDefault,
            defaultDevice(in: InputDevice.all())?.isBluetooth == true
        {
            return "블루투스 마이크는 메뉴에서 직접 고르거나 설정에서 허용해야 합니다"
        }
        return "입력 장치를 찾지 못했습니다"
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
        if level < MeterView.floorDB { level = -.infinity }

        var hold = meter.holdDB
        if level >= hold {
            hold = level
            holdSetAt = now
        } else if now - holdSetAt > Self.holdSeconds {
            hold = max(level, hold - decay)
            if hold < MeterView.floorDB { hold = -.infinity }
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
        menu.removeAllItems()

        if micAllowed {
            menu.addItem(.sectionHeader(title: "음량을 볼 입력 장치"))
            let inputs = InputDevice.all()
            let defaultName = defaultDevice(in: inputs)?.name
            let follow = NSMenuItem(
                title: "시스템 기본값" + (defaultName.map { " (\($0))" } ?? ""),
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
                title: "마이크 권한 허용하기…", action: #selector(openMicrophoneSettings),
                keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let settings = NSMenuItem(
            title: "설정…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(
            withTitle: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    /// Never shown for a menu bar app, but gives the settings window the usual ⌘, ⌘W and ⌘Q.
    private func makeMainMenu() -> NSMenu {
        let appMenu = NSMenu()
        let settings = NSMenuItem(
            title: "설정…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(
            withTitle: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let fileMenu = NSMenu(title: "파일")
        fileMenu.addItem(
            withTitle: "닫기", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let mainMenu = NSMenu()
        for submenu in [appMenu, fileMenu] {
            let item = NSMenuItem()
            item.submenu = submenu
            mainMenu.addItem(item)
        }
        return mainMenu
    }

    @objc private func selectDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        AppSettings.inputDeviceUID = uid
        restart()
    }

    @objc private func followSystemDefault() {
        AppSettings.inputDeviceUID = nil
        restart()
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
