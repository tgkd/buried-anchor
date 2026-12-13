import AppKit

let output = CommandLine.arguments[1]
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func render(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = CGFloat(pixels) / 1024

    let plate = NSRect(x: 100, y: 100, width: 824, height: 824)
    NSColor(srgbRed: 0.11, green: 0.16, blue: 0.24, alpha: 1).setFill()
    NSBezierPath(roundedRect: plate.scaled(scale), xRadius: 185 * scale, yRadius: 185 * scale).fill()

    let knobLevels: [CGFloat] = [0.35, 0.75, 0.55]
    let trackBottom: CGFloat = 260
    let trackTop: CGFloat = 764
    for (index, level) in knobLevels.enumerated() {
        let x = 312 + CGFloat(index) * 200
        let track = NSRect(x: x - 14, y: trackBottom, width: 28, height: trackTop - trackBottom)
        NSColor(white: 1, alpha: 0.25).setFill()
        NSBezierPath(roundedRect: track.scaled(scale), xRadius: 14 * scale, yRadius: 14 * scale).fill()

        let knobY = trackBottom + (trackTop - trackBottom) * level
        let filled = NSRect(x: x - 14, y: trackBottom, width: 28, height: knobY - trackBottom)
        NSColor(srgbRed: 0.98, green: 0.72, blue: 0.27, alpha: 1).setFill()
        NSBezierPath(roundedRect: filled.scaled(scale), xRadius: 14 * scale, yRadius: 14 * scale).fill()

        let knob = NSRect(x: x - 62, y: knobY - 34, width: 124, height: 68)
        NSColor.white.setFill()
        NSBezierPath(roundedRect: knob.scaled(scale), xRadius: 34 * scale, yRadius: 34 * scale).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

extension NSRect {
    func scaled(_ factor: CGFloat) -> NSRect {
        NSRect(x: minX * factor, y: minY * factor, width: width * factor, height: height * factor)
    }
}

for points in [16, 32, 128, 256, 512] {
    for multiplier in [1, 2] {
        let suffix = multiplier == 1 ? "" : "@2x"
        let file = iconset.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        try render(pixels: points * multiplier).write(to: file)
    }
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output]
try iconutil.run()
iconutil.waitUntilExit()
exit(iconutil.terminationStatus)
