import AppKit

/// Whether macOS lets MicMeter use the microphone, as last checked by the app delegate.
@MainActor
final class MicAccess: ObservableObject {
    @Published var isAllowed = false

    static func openSystemSettings() {
        let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        NSWorkspace.shared.open(url)
    }
}
