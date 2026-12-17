import AppKit

/// Horizontal level gauge drawn in the menu bar.
/// Scale: floorDB to 0 dB, with green, yellow and red zones fixed in dB.
final class MeterView: NSView {
    /// Where the bar starts, in dBFS. Set from settings by the app delegate.
    var floorDB: Float = -60 {
        didSet { if floorDB != oldValue { needsDisplay = true } }
    }

    /// Green that stays visible: deep on a light menu bar, bright on a dark one.
    private static let green = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.08, green: 0.86, blue: 0.26, alpha: 1)
            : NSColor(srgbRed: 0.00, green: 0.56, blue: 0.14, alpha: 1)
    }

    private static let zones: [(upTo: Float, color: NSColor)] = [
        (-20, green), (-9, .systemYellow), (0, .systemRed),
    ]

    /// Bar length in dBFS. At or below floorDB the bar is empty.
    var levelDB: Float = -.infinity {
        didSet { if levelDB != oldValue { needsDisplay = true } }
    }

    /// Peak-hold tick that briefly marks the recent peak, in dBFS.
    var holdDB: Float = -.infinity {
        didSet { if holdDB != oldValue { needsDisplay = true } }
    }

    // Let clicks pass through to the status bar button.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let barHeight: CGFloat = 10
        let track = NSRect(
            x: 3, y: ((bounds.height - barHeight) / 2).rounded(),
            width: bounds.width - 6, height: barHeight)
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).addClip()

        NSColor.labelColor.withAlphaComponent(0.3).setFill()
        track.fill()

        func x(_ db: Float) -> CGFloat {
            let clamped = min(max(db, floorDB), 0)
            return track.minX + track.width * CGFloat((clamped - floorDB) / -floorDB)
        }

        var zoneStart = floorDB
        for zone in Self.zones {
            let left = x(zoneStart)
            let right = min(x(zone.upTo), x(levelDB))
            if right > left {
                zone.color.setFill()
                NSRect(x: left, y: track.minY, width: right - left, height: track.height).fill()
            }
            zoneStart = zone.upTo
        }

        if holdDB > floorDB {
            let color = Self.zones.first { holdDB <= $0.upTo }?.color ?? .systemRed
            color.setFill()
            let tickWidth: CGFloat = 1.5
            NSRect(
                x: min(x(holdDB), track.maxX - tickWidth), y: track.minY,
                width: tickWidth, height: track.height
            ).fill()
        }
    }
}
