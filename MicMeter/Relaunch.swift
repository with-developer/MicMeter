import AppKit

/// Quits and opens the app again, such as to show a new language.
///
/// The old instance opens a new one, then quits without unmuting what it muted: the record of
/// those mics is saved, so the new instance keeps showing them as muted and unmutes them when
/// it quits. The new instance waits for the old one to be gone before it starts, so it reads
/// what the old one saved and can register the same global shortcut.
@MainActor
enum Relaunch {
    /// The longest a new instance waits for the old one, in case the old one hangs.
    private static let waitLimit: TimeInterval = 10

    /// True from a successful relaunch until this instance quits, so quitting leaves the
    /// muted mics to the new instance.
    private(set) static var isHandingOver = false

    /// Calls `failed` with the system's reason if the new instance could not be opened;
    /// the app then keeps running.
    static func now(failed: @escaping (Error) -> Void) {
        AppSettings.relaunchFromPID = ProcessInfo.processInfo.processIdentifier
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) {
            _, error in
            DispatchQueue.main.async {
                if let error {
                    AppSettings.relaunchFromPID = nil
                    failed(error)
                } else {
                    isHandingOver = true
                    NSApp.terminate(nil)
                }
            }
        }
    }

    /// Calls `start` once the instance that opened this one has quit, or right away when
    /// this launch is not a relaunch; `start` is told whether it was a relaunch. If the old
    /// instance outlasts the wait, `start` runs anyway and `lateQuit` runs when it does quit,
    /// so what it still held (the global shortcut) can be taken then.
    static func afterPreviousInstanceQuits(
        start: @escaping (_ relaunched: Bool) -> Void, lateQuit: @escaping () -> Void
    ) {
        let pid = AppSettings.relaunchFromPID
        AppSettings.relaunchFromPID = nil
        guard let pid, pid != ProcessInfo.processInfo.processIdentifier else {
            start(false)
            return
        }
        // The old instance may already be gone by now, which is still a relaunch.
        guard let previous = NSRunningApplication(processIdentifier: pid),
            previous.bundleIdentifier == Bundle.main.bundleIdentifier,
            !previous.isTerminated
        else {
            start(true)
            return
        }

        var started = false
        var observer: NSObjectProtocol?
        let startOnce = {
            guard !started else { return }
            started = true
            start(true)
        }
        let previousQuit = {
            guard let current = observer else { return }
            observer = nil
            NSWorkspace.shared.notificationCenter.removeObserver(current)
            if started { lateQuit() } else { startOnce() }
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.processIdentifier == pid else { return }
            MainActor.assumeIsolated { previousQuit() }
        }
        // In case it quit between the check above and adding the observer.
        if previous.isTerminated { previousQuit() }
        DispatchQueue.main.asyncAfter(deadline: .now() + waitLimit) { startOnce() }
    }
}
