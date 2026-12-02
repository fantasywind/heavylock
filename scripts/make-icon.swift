// Renders app/Resources/AppIcon.icns: a 2x4 grid of job slots (running, queued, free) on a dark tile.
// Usage: swift scripts/make-icon.swift <output.icns>
import AppKit

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    let tile = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let path = NSBezierPath(roundedRect: tile, xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(colors: [NSColor(srgbRed: 0.16, green: 0.18, blue: 0.23, alpha: 1), NSColor(srgbRed: 0.07, green: 0.08, blue: 0.11, alpha: 1)])!
        .draw(in: path, angle: -90)
    let blue = NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 1)
    let orange = NSColor(srgbRed: 1, green: 159 / 255, blue: 10 / 255, alpha: 1)
    let cell = 150 * s, gap = 34 * s
    let x0 = tile.midX - (4 * cell + 3 * gap) / 2, y0 = tile.midY - (2 * cell + gap) / 2
    for i in 0..<8 {
        let col = CGFloat(i % 4), row = CGFloat(1 - i / 4)
        let r = NSRect(x: x0 + col * (cell + gap), y: y0 + row * (cell + gap), width: cell, height: cell)
        let p = NSBezierPath(roundedRect: r, xRadius: 30 * s, yRadius: 30 * s)
        switch i {
        case 0, 1, 2, 4: blue.setFill(); p.fill()
        case 5:
            orange.setStroke(); p.lineWidth = 18 * s
            NSBezierPath(roundedRect: r.insetBy(dx: 9 * s, dy: 9 * s), xRadius: 24 * s, yRadius: 24 * s).apply { $0.lineWidth = 18 * s; $0.stroke() }
        default:
            NSColor(white: 1, alpha: 0.28).setFill()
            NSBezierPath(ovalIn: NSRect(x: r.midX - 18 * s, y: r.midY - 18 * s, width: 36 * s, height: 36 * s)).fill()
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

extension NSBezierPath { func apply(_ f: (NSBezierPath) -> Void) { f(self) } }

let out = CommandLine.arguments.dropFirst().first ?? "AppIcon.icns"
let set = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon-\(getpid()).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try render(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", out]
try p.run(); p.waitUntilExit()
try? FileManager.default.removeItem(at: set)
exit(p.terminationStatus)
