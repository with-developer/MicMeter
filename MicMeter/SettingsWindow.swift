import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

/// The "open at login" registration, read from the system rather than from a saved value.
@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var status = SMAppService.mainApp.status
    @Published var errorMessage: String?

    /// On when registered, including while it still waits for approval in System Settings.
    var isOn: Bool { status == .enabled || status == .requiresApproval }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    func setOn(_ on: Bool) {
        errorMessage = nil
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorMessage = "바꾸지 못했습니다: \(error.localizedDescription)"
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
        let named = { (device: InputDevice) in muteDeviceUID == nil ? "\(device.name): " : "" }
        switch mute.target {
        case .ready(let device, let muted):
            if muted { return ("\(named(device))지금 꺼져 있습니다.", false) }
            return muteDeviceUID == nil ? ("지금 대상: \(device.name)", false) : nil
        case .unsupported(let device):
            return ("\(named(device))이 장치는 음소거를 지원하지 않습니다.", true)
        case .missing:
            return ("이 장치가 연결되어 있지 않습니다. 연결되면 음소거할 수 있습니다.", true)
        case .none:
            return ("음소거할 장치를 찾지 못했습니다.", true)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle(
                        "로그인 시 자동으로 열기",
                        isOn: Binding(get: { loginItem.isOn }, set: { loginItem.setOn($0) }))
                    if loginItem.status == .requiresApproval {
                        LabeledContent {
                            Button("로그인 항목 열기") { SMAppService.openSystemSettingsLoginItems() }
                        } label: {
                            Text("시스템 설정의 로그인 항목에서 MicMeter를 허용해야 합니다.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let message = loginItem.errorMessage {
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    Toggle(isOn: $openBluetoothDefault) {
                        Text("블루투스 마이크도 자동으로 열기")
                        Text("시스템 기본 입력이 블루투스일 때도 음량을 봅니다. 에어팟 같은 블루투스 이어폰은 마이크가 열리면 통화 모드로 바뀌어 음질이 떨어질 수 있습니다.")
                    }
                }
                Section("마이크 음소거") {
                    Picker("음소거할 장치", selection: muteDevice) {
                        Text("음량을 보는 장치와 같은 장치").tag(String?.none)
                        Divider()
                        ForEach(mute.inputs, id: \.uid) { input in
                            Text(input.name).tag(Optional(input.uid))
                        }
                        if let uid = muteDeviceUID, !mute.inputs.contains(where: { $0.uid == uid }) {
                            Text("\(muteDeviceName ?? uid) (연결되지 않음)").tag(Optional(uid))
                        }
                    }
                    if let status = targetStatus {
                        Text(status.text)
                            .font(.callout)
                            .foregroundStyle(status.isProblem ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    }
                    LabeledContent("마이크 끄고 켜기 단축키") {
                        HotKeyField(mute: mute)
                    }
                    if let failed = mute.failedHotKey {
                        Text("\(failed.displayString): 다른 앱이 이미 쓰고 있어 등록하지 못했습니다. 다른 단축키를 고르세요.")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            Text("버전 \(version)")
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
                Button("끄기") { saved = "" }
            }
        }
        .onChange(of: mute.isRecordingHotKey) { recordingChanged() }
        .onDisappear {
            mute.isRecordingHotKey = false
            recordingChanged()
        }
    }

    private var label: String {
        if mute.isRecordingHotKey { return "키를 누르세요" }
        return HotKey(savedValue: saved)?.displayString ?? "없음"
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
        loginItem.errorMessage = nil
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
        window.title = "MicMeter 설정"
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
