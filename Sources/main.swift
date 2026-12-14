import AVFoundation
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let savedDeviceKey = "inputDeviceUID"
    private static let preferredDeviceUID = "BlackHole2ch_UID"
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

        InputDevice.onListChange { [weak self] in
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

    private func devicesChanged() {
        let inputs = InputDevice.all()
        if let device, inputs.contains(where: { $0.id == device.id && $0.uid == device.uid }) {
            return
        }
        restart()
    }

    /// Restarts level reading on the chosen device (BlackHole 2ch if none was chosen).
    private func restart() {
        tap.stop()
        device = nil
        if micAllowed {
            let wantedUID =
                UserDefaults.standard.string(forKey: Self.savedDeviceKey) ?? Self.preferredDeviceUID
            if let wanted = InputDevice.all().first(where: { $0.uid == wantedUID }),
                tap.start(device: wanted.id)
            {
                device = wanted
            }
        }

        meter.levelDB = -.infinity
        meter.holdDB = -.infinity
        meter.isHidden = device == nil
        statusItem.button?.image =
            device == nil
            ? NSImage(systemSymbolName: "mic.slash", accessibilityDescription: "음량 표시 꺼짐") : nil
        statusItem.button?.toolTip =
            device.map { "\($0.name) 음량" }
            ?? (micAllowed ? "입력 장치를 찾지 못했습니다" : "마이크 권한이 필요합니다")
        if logLevels {
            NSLog("MicMeter: micAllowed=%d device=%@", micAllowed ? 1 : 0, device?.name ?? "none")
        }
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
            for input in InputDevice.all() {
                let item = NSMenuItem(
                    title: input.name, action: #selector(selectDevice(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = input.uid
                item.state = input.uid == device?.uid ? .on : .off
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
        menu.addItem(
            withTitle: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func selectDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        UserDefaults.standard.set(uid, forKey: Self.savedDeviceKey)
        restart()
    }

    @objc private func openMicrophoneSettings() {
        let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        NSWorkspace.shared.open(url)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
