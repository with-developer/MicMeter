import AppKit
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

struct SettingsView: View {
    @ObservedObject var loginItem: LoginItem
    @AppStorage(AppSettings.Key.openBluetoothDefault) private var openBluetoothDefault = false
    /// Called after the Bluetooth setting changes, to pick the device to read again.
    let onBluetoothChange: () -> Void

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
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
                    .onChange(of: openBluetoothDefault) { onBluetoothChange() }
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

/// Owns the one settings window. Closing it only hides it; the app keeps running.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let loginItem = LoginItem()
    private let onBluetoothChange: () -> Void
    private var window: NSWindow?

    init(onBluetoothChange: @escaping () -> Void) {
        self.onBluetoothChange = onBluetoothChange
        super.init()
    }

    func show() {
        loginItem.errorMessage = nil
        loginItem.refresh()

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
            rootView: SettingsView(loginItem: loginItem, onBluetoothChange: onBluetoothChange))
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
        NSApp.hide(nil)
    }
}
