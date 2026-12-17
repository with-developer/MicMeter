import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

/// The "open at login" registration, read from the system rather than from a saved value.
@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var status = SMAppService.mainApp.status
    /// Our own line for a failed change, with the system's reason under it.
    @Published var error: (message: String, reason: String)?

    /// On when registered, including while it still waits for approval in System Settings.
    var isOn: Bool { status == .enabled || status == .requiresApproval }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    func setOn(_ on: Bool) {
        self.error = nil
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            self.error = (
                on
                    ? String(localized: "Couldn’t add MicMeter to Login Items.")
                    : String(localized: "Couldn’t remove MicMeter from Login Items."),
                error.localizedDescription
            )
        }
        refresh()
    }
}

/// Only reads and writes settings. The app delegate reacts to the changes in UserDefaults.
struct SettingsView: View {
    @ObservedObject var loginItem: LoginItem
    @ObservedObject var mute: MuteController
    @AppStorage(AppSettings.Key.openBluetoothDefault) private var openBluetoothDefault = false
    @AppStorage(AppSettings.Key.muteDeviceUID) private var muteDeviceUID: String?
    @AppStorage(AppSettings.Key.muteDeviceName) private var muteDeviceName: String?

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    /// Saves the picked device's name with it, to name it while it is not connected.
    /// Picking the not-connected entry again keeps the name saved before.
    private var muteDevice: Binding<String?> {
        Binding(
            get: { muteDeviceUID },
            set: { uid in
                if let uid {
                    if let name = mute.inputs.first(where: { $0.uid == uid })?.name {
                        muteDeviceName = name
                    } else if uid != muteDeviceUID {
                        muteDeviceName = nil
                    }
                } else {
                    muteDeviceName = nil
                }
                muteDeviceUID = uid
            })
    }

    private var targetStatus: (text: String, isProblem: Bool)? {
        // With "same device" picked, the status names the device that follows the level.
        let followsLevel = muteDeviceUID == nil
        switch mute.target {
        case .ready(let device, let muted):
            if muted {
                return (followsLevel
                    ? String(localized: "\(device.name): Currently muted.")
                    : String(localized: "Currently muted."), false)
            }
            return followsLevel ? (String(localized: "Current device: \(device.name)"), false) : nil
        case .unsupported(let device):
            return (followsLevel
                ? String(localized: "\(device.name): This device can’t be muted.")
                : String(localized: "This device can’t be muted."), true)
        case .missing:
            return (String(localized: "This device isn’t connected. You can mute it once it’s connected."), true)
        case .none:
            return (String(localized: "Couldn’t find a device to mute."), true)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle(
                        "Open at Login",
                        isOn: Binding(get: { loginItem.isOn }, set: { loginItem.setOn($0) }))
                    if loginItem.status == .requiresApproval {
                        LabeledContent {
                            Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                        } label: {
                            Text("Allow MicMeter in Login Items in System Settings.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let error = loginItem.error {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(error.message)
                                .foregroundStyle(.red)
                            Text(error.reason)
                                .foregroundStyle(.secondary)
                        }
                        .font(.callout)
                    }
                }
                Section {
                    Toggle(isOn: $openBluetoothDefault) {
                        Text("Show level for Bluetooth earbuds")
                        Text("Shows the level even when Bluetooth earbuds such as AirPods are the default input. Turning this on switches the earbuds to call mode, which can lower music quality.")
                    }
                }
                Section("Microphone Mute") {
                    Picker("Device to mute", selection: muteDevice) {
                        Text("Same as the level meter").tag(String?.none)
                        Divider()
                        ForEach(mute.inputs, id: \.uid) { input in
                            Text(input.name).tag(Optional(input.uid))
                        }
                        if let uid = muteDeviceUID, !mute.inputs.contains(where: { $0.uid == uid }) {
                            Text("\(muteDeviceName ?? uid) (not connected)").tag(Optional(uid))
                        }
                    }
                    if let status = targetStatus {
                        Text(status.text)
                            .font(.callout)
                            .foregroundStyle(status.isProblem ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    }
                    LabeledContent("Mute/unmute shortcut") {
                        HotKeyField(mute: mute)
                    }
                    if let failed = mute.failedHotKey {
                        Text("\(failed.displayString) is in use by another app. Choose a different shortcut.")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            Text("Version \(version)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.bottom, 14)
        }
        .frame(width: 440)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Picks up an approval given in System Settings while the window was open.
            loginItem.refresh()
        }
    }
}

/// Records a shortcut: click, then press the keys. Esc cancels.
/// Keys are read only while the settings window is in front (a local event monitor).
struct HotKeyField: View {
    @ObservedObject var mute: MuteController
    @AppStorage(AppSettings.Key.muteHotKey) private var saved = AppSettings.defaultMuteHotKeyValue
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            Button {
                mute.isRecordingHotKey.toggle()
            } label: {
                Text(label)
                    .frame(minWidth: 80)
                    .foregroundStyle(mute.isRecordingHotKey ? .secondary : .primary)
            }
            if !saved.isEmpty, !mute.isRecordingHotKey {
                Button("Clear") { saved = "" }
            }
        }
        .onChange(of: mute.isRecordingHotKey) { recordingChanged() }
        .onDisappear {
            mute.isRecordingHotKey = false
            recordingChanged()
        }
    }

    private var label: String {
        if mute.isRecordingHotKey { return String(localized: "Type shortcut") }
        return HotKey(savedValue: saved)?.displayString ?? String(localized: "None")
    }

    private func recordingChanged() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        guard mute.isRecordingHotKey else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // In case recording ended without this view hearing of it.
            guard mute.isRecordingHotKey else { return event }
            if event.keyCode == UInt16(kVK_Escape),
                event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])
            {
                mute.isRecordingHotKey = false
            } else if let key = HotKey(event: event) {
                saved = key.savedValue
                mute.isRecordingHotKey = false
            } else {
                NSSound.beep()
            }
            return nil
        }
    }
}

/// Owns the one settings window. Closing it only hides it; the app keeps running.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let loginItem = LoginItem()
    private let mute: MuteController
    private var window: NSWindow?

    init(mute: MuteController) {
        self.mute = mute
        super.init()
    }

    func show() {
        loginItem.error = nil
        loginItem.refresh()
        mute.refresh()

        let window = self.window ?? makeWindow()
        self.window = window
        // A menu bar (accessory) app is not active, and the system may refuse to activate it,
        // so the window is also put in front of other apps' windows explicitly.
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(
            rootView: SettingsView(loginItem: loginItem, mute: mute))
        hosting.sizingOptions = .preferredContentSize
        let window = NSWindow(contentViewController: hosting)
        window.title = String(localized: "MicMeter Settings")
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    /// Hands activation back to the app that was in front, so ⌘Q and other keys reach it
    /// instead of MicMeter, which `show()` made active.
    func windowWillClose(_ notification: Notification) {
        mute.isRecordingHotKey = false
        NSApp.hide(nil)
    }

    /// Stops recording a shortcut once the window is no longer in front.
    func windowDidResignKey(_ notification: Notification) {
        mute.isRecordingHotKey = false
    }
}
