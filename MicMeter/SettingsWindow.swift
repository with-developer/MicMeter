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

/// The app's language, picked here or in System Settings (Language & Region > Applications).
@MainActor
final class AppLanguage: ObservableObject {
    /// The app's languages, each named in itself. Names are not translated.
    static let choices: [(code: String, name: String)] = [
        ("en", "English"),
        ("ko", "한국어"),
        ("ja", "日本語"),
        ("zh-Hans", "简体中文"),
        ("zh-Hant", "繁體中文"),
        ("de", "Deutsch"),
        ("fr", "Français"),
        ("es", "Español"),
        ("it", "Italiano"),
        ("pt-BR", "Português (Brasil)"),
        ("ru", "Русский"),
        ("nl", "Nederlands"),
        ("pl", "Polski"),
        ("tr", "Türkçe"),
        ("vi", "Tiếng Việt"),
        ("id", "Bahasa Indonesia"),
    ]

    /// One of the choices' codes, or nil to follow the system.
    @Published private(set) var picked: String?
    /// Our own line for a failed restart, with the system's reason under it.
    @Published var error: (message: String, reason: String)?
    /// On from the restart click until the app quits, or until opening it again failed.
    /// A second click would open a second new instance.
    @Published private(set) var isRestarting = false

    init() { refresh() }

    /// Reads the saved value again, in case it was changed in System Settings.
    /// A value matching none of the choices (such as "ko-KR") shows as the closest one.
    func refresh() {
        picked = AppSettings.appLanguage.flatMap { saved in
            let codes = Self.choices.map(\.code)
            return Bundle.preferredLocalizations(from: codes, forPreferences: [saved])
                .first { codes.contains($0) }
        }
    }

    func pick(_ code: String?) {
        error = nil
        // Only a change is written, so a value set in System Settings is not replaced by
        // reopening the same choice.
        guard code != picked else { return }
        AppSettings.appLanguage = code
        picked = code
    }

    /// Whether the language in use differs from the one the picked value gives on launch.
    var needsRestart: Bool {
        let inUse = Bundle.main.preferredLocalizations.first
        let preferences = picked.map { [$0] } ?? Self.systemLanguages
        // Without the system list (if it cannot be read) the answer would be a guess.
        guard !preferences.isEmpty else { return false }
        let next = Bundle.preferredLocalizations(
            from: Bundle.main.localizations.filter { $0 != "Base" }, forPreferences: preferences
        ).first
        return next != inUse
    }

    /// The system's language list, without this app's own setting.
    private static var systemLanguages: [String] {
        UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?[
            AppSettings.Key.appleLanguages] as? [String] ?? []
    }

    func restart() {
        guard !isRestarting else { return }
        error = nil
        isRestarting = true
        Relaunch.now { [weak self] error in
            self?.isRestarting = false
            self?.error = (
                String(localized: "Couldn’t restart MicMeter. Quit it and open it again."),
                error.localizedDescription
            )
        }
    }
}

/// Only reads and writes settings. The app delegate reacts to the changes in UserDefaults.
struct SettingsView: View {
    @ObservedObject var access: MicAccess
    @ObservedObject var hint: SettingsHint
    @ObservedObject var loginItem: LoginItem
    @ObservedObject var mute: MuteController
    @ObservedObject var language: AppLanguage
    @AppStorage(AppSettings.Key.openBluetoothDefault) private var openBluetoothDefault = false
    @AppStorage(AppSettings.Key.gaugeFloorDB) private var gaugeFloorDB = AppSettings.defaultGaugeFloorDB
    @AppStorage(AppSettings.Key.muteDeviceUID) private var muteDeviceUID: String?
    @AppStorage(AppSettings.Key.muteDeviceName) private var muteDeviceName: String?

    /// A MicMeter page on the website, in Korean when the app shows Korean and otherwise in
    /// English, the two languages the site has.
    private static func sitePage(_ page: String) -> URL {
        let korean = Bundle.main.preferredLocalizations.first == "ko"
        return URL(string: "https://with-developer.github.io/\(korean ? "ko/" : "")micmeter/\(page)/")!
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    /// Saves the picked device's name with it, to name it while it is not connected.
    /// Picking the not-connected entry again keeps the name saved before.
    private var muteDevice: Binding<String?> {
        Binding(
            // The same USB mic on another port has another UID.
            get: { muteDeviceUID.map { InputDevice.find($0, in: mute.inputs)?.uid ?? $0 } },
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

    /// Shows a saved value that is not one of the choices as the default, as the gauge does.
    private var gaugeFloor: Binding<Int> {
        Binding(
            get: {
                AppSettings.gaugeFloorChoices.contains(gaugeFloorDB)
                    ? gaugeFloorDB : AppSettings.defaultGaugeFloorDB
            },
            set: { gaugeFloorDB = $0 })
    }

    /// The device to mute, and under it the default input when that is muted too.
    private var targetStatuses: [(text: String, isProblem: Bool)] {
        [targetStatus, defaultInputStatus].compactMap { $0 }
    }

    private var defaultInputStatus: (text: String, isProblem: Bool)? {
        guard mute.targets.count > 1, case .ready = mute.target else { return nil }
        switch mute.targets[1] {
        case .ready(let device, _):
            return (String(localized: "Also mutes the default input: \(device.name)"), false)
        case .unsupported(let device):
            return (String(localized: "\(device.name): This device can’t be muted."), true)
        case .missing, .none:
            return nil
        }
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
                if hint.isShown || !access.isAllowed {
                    Section {
                        if hint.isShown {
                            Label {
                                Text("MicMeter is in the menu bar at the top of the screen.")
                                Text("Click the gauge or the microphone icon to mute your microphone or choose another one. If you don’t see either, the menu bar may be full: quit a few other menu bar apps.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            } icon: {
                                Image(systemName: "menubar.arrow.up.rectangle")
                            }
                        }
                        if !access.isAllowed {
                            LabeledContent("Microphone access needed") {
                                Button("Allow Microphone Access…") { MicAccess.openSystemSettings() }
                            }
                        }
                    }
                }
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
                    Picker(selection: gaugeFloor) {
                        Text("−60 dB (most sensitive)").tag(-60)
                        Text("−50 dB").tag(-50)
                        Text("−40 dB (noisy mics)").tag(-40)
                    } label: {
                        Text("Gauge starts at")
                        Text("Raise it if the gauge moves when you are not speaking.")
                    }
                }
                Section("Microphone Mute") {
                    Picker("Device to mute", selection: muteDevice) {
                        Text("Same as the level meter").tag(String?.none)
                        Divider()
                        ForEach(mute.inputs, id: \.uid) { input in
                            Text(input.name).tag(Optional(input.uid))
                        }
                        if let uid = muteDeviceUID, InputDevice.find(uid, in: mute.inputs) == nil {
                            Text("\(muteDeviceName ?? uid) (not connected)").tag(Optional(uid))
                        }
                    }
                    if !targetStatuses.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(targetStatuses, id: \.text) { status in
                                Text(status.text)
                                    .foregroundStyle(
                                        status.isProblem ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                            }
                        }
                        .font(.callout)
                    }
                    LabeledContent("Mute/unmute shortcut") {
                        HotKeyField(mute: mute)
                    }
                    if let problem = mute.recordingProblem {
                        Text(problem)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                    if let failed = mute.failedHotKey {
                        Text("\(failed.displayString) is in use by another app. Choose a different shortcut.")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    Picker(
                        "Language",
                        selection: Binding(get: { language.picked }, set: { language.pick($0) })
                    ) {
                        Text("Same as System").tag(String?.none)
                        Divider()
                        ForEach(AppLanguage.choices, id: \.code) { choice in
                            Text(verbatim: choice.name).tag(Optional(choice.code))
                        }
                    }
                    if language.needsRestart {
                        LabeledContent {
                            Button("Restart Now") { language.restart() }
                                .disabled(language.isRestarting)
                        } label: {
                            Text("The new language appears after MicMeter restarts.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let error = language.error {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(error.message)
                                .foregroundStyle(.red)
                            Text(error.reason)
                                .foregroundStyle(.secondary)
                        }
                        .font(.callout)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Text("Version \(version)")
                    .foregroundStyle(.secondary)
                Text(verbatim: "·").foregroundStyle(.tertiary)
                Link("Privacy Policy", destination: Self.sitePage("privacy"))
                Text(verbatim: "·").foregroundStyle(.tertiary)
                Link("Support", destination: Self.sitePage("support"))
            }
            .font(.footnote)
            .padding(.bottom, 14)
        }
        .frame(width: 440)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Picks up an approval or a language given in System Settings while the window was open.
            loginItem.refresh()
            language.refresh()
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
            let key = HotKey(event: event)
            if event.keyCode == UInt16(kVK_Escape), key.modifiers.isEmpty {
                mute.isRecordingHotKey = false
            } else if key.isFreeForGlobalUse {
                saved = key.savedValue
                mute.isRecordingHotKey = false
            } else if NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
                // ⌘W, ⌘Q and ⌘, do what they always do.
                mute.isRecordingHotKey = false
            } else {
                mute.recordingProblem = String(
                    localized: "Hold at least two of ⌃ ⌥ ⇧ ⌘, including ⌃ or ⌘. For example, ⌃⌥M.")
                NSSound.beep()
            }
            return nil
        }
    }
}

/// Where to find MicMeter, shown on top of the settings when the user may be looking for it.
@MainActor
final class SettingsHint: ObservableObject {
    @Published var isShown = false
}

/// Owns the one settings window. Closing it only hides it; the app keeps running.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let loginItem = LoginItem()
    private let language = AppLanguage()
    private let mute: MuteController
    private let access: MicAccess
    private let hint = SettingsHint()
    private var window: NSWindow?

    init(mute: MuteController, access: MicAccess) {
        self.mute = mute
        self.access = access
        super.init()
    }

    func show(showsHint: Bool = false) {
        hint.isShown = showsHint
        loginItem.error = nil
        loginItem.refresh()
        language.error = nil
        language.refresh()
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
            rootView: SettingsView(
                access: access, hint: hint, loginItem: loginItem, mute: mute, language: language))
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
