import AppKit

// A folder map rendered at each native icon size.
let iconset = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = size * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let t = NSAffineTransform()
        t.scale(by: CGFloat(px) / 100)
        t.concat()
        func block(_ box: NSRect, _ radius: CGFloat, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat) {
            NSColor(srgbRed: r, green: g, blue: b, alpha: 1).setFill()
            NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius).fill()
        }
        block(NSRect(x: 7, y: 7, width: 86, height: 86), 20, 0.05, 0.13, 0.16)
        block(NSRect(x: 18, y: 29, width: 37, height: 48), 4, 0.28, 0.77, 0.68)
        block(NSRect(x: 59, y: 49, width: 23, height: 28), 3, 0.55, 0.76, 0.94)
        block(NSRect(x: 59, y: 29, width: 23, height: 16), 3, 0.91, 0.67, 0.35)
        block(NSRect(x: 18, y: 19, width: 64, height: 6), 3, 0.18, 0.36, 0.40)
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        let file = iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try rep.representation(using: .png, properties: [:])!.write(to: file)
    }
}
