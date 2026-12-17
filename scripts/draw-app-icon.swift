// Usage: swift scripts/draw-app-icon.swift   (rewrites the PNGs and Contents.json in MicMeter/Assets.xcassets/AppIcon.appiconset)
//
// Draws the MicMeter app icon: a microphone standing on a green/yellow/red level meter.
// Each macOS slot is drawn at its own pixel size rather than shrunk from 1024,
// and the 16/32/64 px versions drop the grille slots and use thicker shapes so they stay crisp.
// At 16 px the holder (U shape) is left out too: there it merges with the capsule into a face-like blob.
// Only CoreGraphics drawing; no external images or fonts.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let repoRoot = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    .deletingLastPathComponent().deletingLastPathComponent()
let assetsDir = repoRoot.appendingPathComponent("MicMeter/Assets.xcassets")
let iconSetDir = assetsDir.appendingPathComponent("AppIcon.appiconset")

// MARK: - Colors (taken from MeterView.swift)

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r, green: g, blue: b, alpha: a)
}
let meterGreen = rgb(0.08, 0.86, 0.26)
let meterYellow = rgb(1.00, 0.80, 0.00)
let meterRed = rgb(1.00, 0.23, 0.19)
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

// MARK: - Helpers

func linearGradient(_ ctx: CGContext, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    let g = CGGradient(colorsSpace: sRGB, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func rr(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)
}

/// Horizontal level meter with green / yellow / red zones, like MeterView. dB scale -60...0.
func drawMeter(_ ctx: CGContext, track: CGRect, radius: CGFloat, level: CGFloat, hold: CGFloat?, tickWidth: CGFloat) {
    func x(_ db: CGFloat) -> CGFloat { track.minX + track.width * (min(max(db, -60), 0) + 60) / 60 }
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: track, cornerWidth: radius, cornerHeight: radius, transform: nil))
    ctx.clip()
    ctx.setFillColor(rgb(1, 1, 1, 0.16))
    ctx.fill(track)
    var start: CGFloat = -60
    for (upTo, color) in [(CGFloat(-20), meterGreen), (-9, meterYellow), (0, meterRed)] {
        let left = x(start), right = min(x(upTo), x(level))
        if right > left {
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: left, y: track.minY, width: right - left, height: track.height))
        }
        start = upTo
    }
    if let hold {
        let color = hold <= -20 ? meterGreen : hold <= -9 ? meterYellow : meterRed
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: min(x(hold), track.maxX - tickWidth), y: track.minY, width: tickWidth, height: track.height))
    }
    ctx.restoreGState()
}

// MARK: - Icon

/// Draws the icon at `px` pixels. Coordinates below are in a 1024 design space, top-down.
func drawIcon(px: Int) -> CGImage {
    let tiny = px <= 16       // 16: no holder, only capsule, stem and meter
    let small = px <= 32      // 16, 32: simplest shapes
    let medium = px <= 64     // 64: no grille slots, slightly thicker lines

    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setShouldAntialias(true)
    let s = CGFloat(px) / 1024
    ctx.translateBy(x: 0, y: CGFloat(px))
    ctx.scaleBy(x: s, y: -s)

    // macOS icon grid: 824 body at 100 inset, ~185 corner radius.
    let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyRadius: CGFloat = 185
    let body = CGPath(roundedRect: bodyRect, cornerWidth: bodyRadius, cornerHeight: bodyRadius, transform: nil)

    // Drop shadow (offsets are in device space, y up).
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12 * s), blur: max(28 * s, 1), color: rgb(0, 0, 0, 0.32))
    ctx.addPath(body)
    ctx.setFillColor(rgb(0.5, 0.5, 0.5))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(body)
    ctx.clip()
    linearGradient(ctx, [rgb(0.20, 0.21, 0.24), rgb(0.08, 0.08, 0.10)],
                   from: CGPoint(x: 512, y: 100), to: CGPoint(x: 512, y: 924))

    // Small sizes: wider capsule, thicker holder, taller meter.
    // At 16 px each 64 units is one pixel: the capsule (4 px) and stem (2 px) sit on whole pixels.
    let capsuleW: CGFloat = tiny ? 256 : small ? 230 : medium ? 206 : 190
    let capsuleTop: CGFloat = tiny ? 192 : 196
    let capsuleH: CGFloat = tiny ? 320 : 330
    let line: CGFloat = tiny ? 128 : small ? 64 : medium ? 46 : 34
    let holderR: CGFloat = small ? 175 : 155
    let meterH: CGFloat = small ? 150 : medium ? 112 : 92
    let meterW: CGFloat = small ? 640 : 560

    // Capsule
    ctx.saveGState()
    ctx.addPath(rr(512 - capsuleW / 2, capsuleTop, capsuleW, capsuleH, capsuleW / 2))
    ctx.clip()
    linearGradient(ctx, [rgb(1, 1, 1), rgb(0.80, 0.82, 0.86)],
                   from: CGPoint(x: 512, y: capsuleTop), to: CGPoint(x: 512, y: capsuleTop + capsuleH))
    if !medium {
        ctx.setFillColor(rgb(0.08, 0.08, 0.10, 0.22))
        for y in stride(from: CGFloat(282), through: 402, by: 40) {
            ctx.addPath(rr(462, y, 100, 14, 7))
            ctx.fillPath()
        }
    }
    ctx.restoreGState()

    // Holder (U shape) and stem. Without the holder the stem starts right under the capsule.
    ctx.setStrokeColor(rgb(0.93, 0.94, 0.96))
    ctx.setLineWidth(line)
    if !tiny {
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: 512 - holderR, y: 396))
        ctx.addLine(to: CGPoint(x: 512 - holderR, y: 430))
        ctx.addArc(center: CGPoint(x: 512, y: 430), radius: holderR, startAngle: .pi, endAngle: 0, clockwise: true)
        ctx.addLine(to: CGPoint(x: 512 + holderR, y: 396))
        ctx.strokePath()
    }
    let meterTop: CGFloat = small ? 680 : 690
    ctx.setLineCap(.butt)
    ctx.move(to: CGPoint(x: 512, y: tiny ? capsuleTop + capsuleH - 1 : 430 + holderR - 1))
    ctx.addLine(to: CGPoint(x: 512, y: meterTop))
    ctx.strokePath()

    // Meter (no peak tick at the smallest sizes; it would blur into the red)
    drawMeter(ctx, track: CGRect(x: 512 - meterW / 2, y: meterTop, width: meterW, height: meterH),
              radius: small ? 36 : 24, level: -6, hold: small ? nil : -2.5, tickWidth: medium ? 22 : 16)
    ctx.restoreGState()

    // Subtle edge line so the shape reads on any background.
    if !small {
        ctx.addPath(CGPath(roundedRect: bodyRect.insetBy(dx: 1.5, dy: 1.5),
                           cornerWidth: bodyRadius - 1.5, cornerHeight: bodyRadius - 1.5, transform: nil))
        ctx.setStrokeColor(rgb(1, 1, 1, 0.12))
        ctx.setLineWidth(3)
        ctx.strokePath()
    }
    return ctx.makeImage()!
}

// MARK: - Write the icon set

func savePNG(_ image: CGImage, _ url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(url.path)") }
}

try FileManager.default.createDirectory(at: iconSetDir, withIntermediateDirectories: true)

var images: [[String: String]] = []
var cache: [Int: CGImage] = [:]
for point in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = point * scale
        let file = "icon_\(point)x\(point)\(scale == 2 ? "@2x" : "").png"
        let image = cache[px] ?? drawIcon(px: px)
        cache[px] = image
        savePNG(image, iconSetDir.appendingPathComponent(file))
        images.append(["filename": file, "idiom": "mac", "scale": "\(scale)x", "size": "\(point)x\(point)"])
        print("wrote", file)
    }
}

func writeJSON(_ object: Any, _ url: URL) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try (data + Data("\n".utf8)).write(to: url)
}
let info = ["author": "xcode", "version": 1] as [String: Any]
try writeJSON(["images": images, "info": info], iconSetDir.appendingPathComponent("Contents.json"))
try writeJSON(["info": info], assetsDir.appendingPathComponent("Contents.json"))
