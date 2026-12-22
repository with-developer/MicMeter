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
    private(set) var levelDB: Float = -.infinity
    /// Peak-hold tick that briefly marks the recent peak, in dBFS.
    private(set) var holdDB: Float = -.infinity

    /// The menu bars of other displays show copies of this view. AppKit makes them again each
    /// time the view needs display, which costs far more than drawing the view itself. So only
    /// every third frame does that, and the frames between redraw just the layer.
    private static let framesPerCopy = 3
    private var framesSinceCopy = 0
    private var copiesAreOld = false

    /// Shows new values. Called on every frame, changed or not, so the copies catch up.
    func show(levelDB: Float, holdDB: Float) {
        let changed =
            pixel(levelDB) != pixel(self.levelDB) || pixel(holdDB) != pixel(self.holdDB)
        self.levelDB = levelDB
        self.holdDB = holdDB
        if changed {
            copiesAreOld = true
            layer?.setNeedsDisplay()
        }
        framesSinceCopy += 1
        if copiesAreOld, framesSinceCopy >= Self.framesPerCopy {
            needsDisplay = true
            copiesAreOld = false
            framesSinceCopy = 0
        }
    }

    private var track: NSRect {
        let height: CGFloat = 10
        return NSRect(
            x: 3, y: ((bounds.height - height) / 2).rounded(), width: bounds.width - 6, height: height)
    }

    private func x(_ db: Float) -> CGFloat {
        let clamped = min(max(db, floorDB), 0)
        return track.minX + track.width * CGFloat((clamped - floorDB) / -floorDB)
    }

    /// The Retina pixel column a level reaches, or nil below the gauge.
    private func pixel(_ db: Float) -> Int? {
        db > floorDB ? Int((x(db) * 2).rounded()) : nil
    }

    // Let clicks pass through to the status bar button.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let track = track
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).addClip()

        NSColor.labelColor.withAlphaComponent(0.3).setFill()
        track.fill()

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
