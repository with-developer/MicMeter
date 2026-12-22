import SwiftUI

/// A short message under the menu bar item that goes away by itself, for a shortcut that could
/// not do its job. It takes no focus and needs no notification permission.
@MainActor
final class StatusNotice {
    private static let seconds: TimeInterval = 4

    private let popover = NSPopover()
    private var closing: DispatchWorkItem?

    init() {
        popover.behavior = .applicationDefined
    }

    func show(_ text: String, under button: NSStatusBarButton) {
        let hosting = NSHostingController(
            rootView: Text(text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 280, alignment: .leading)
                .padding(12))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSAccessibility.post(
            element: button, notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])

        closing?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.popover.close() }
        closing = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.seconds, execute: work)
    }
}
