// Usage: swift tools/make_icon.swift Resources/AppIcon.icns
import AppKit

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    func c(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
        NSColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
    }
    // Background squircle
    let bg = NSBezierPath(roundedRect: NSRect(x: s * 0.06, y: s * 0.06, width: s * 0.88, height: s * 0.88), xRadius: s * 0.2, yRadius: s * 0.2)
    NSGradient(colors: [c(0x5B9CFF), c(0x5A3DFF)])!.draw(in: bg, angle: -60)
    // Monitor body
    let mw = s * 0.56, mh = s * 0.38
    let mx = (s - mw) / 2, my = s * 0.40
    NSColor.white.setFill()
    NSBezierPath(roundedRect: NSRect(x: mx, y: my, width: mw, height: mh), xRadius: s * 0.04, yRadius: s * 0.04).fill()
    // Screen
    let inset = s * 0.022
    let screen = NSRect(x: mx + inset, y: my + inset, width: mw - 2 * inset, height: mh - 2 * inset)
    NSGradient(colors: [c(0x1B2A6B), c(0x3B2BB8)])!.draw(in: NSBezierPath(roundedRect: screen, xRadius: s * 0.025, yRadius: s * 0.025), angle: -60)
    // Sharp "pixel" mark: a crisp 2x2 grid of squares, the idea behind HiDPI
    let cell = s * 0.06, gap = 0 as CGFloat
    let gx = screen.midX - (cell * 2 + gap) / 2, gy = screen.midY - (cell * 2 + gap) / 2
    for i in 0..<2 { for j in 0..<2 {
        c(0xFFFFFF, (i + j) % 2 == 0 ? 1 : 0.22).setFill()
        NSBezierPath(rect: NSRect(x: gx + CGFloat(i) * (cell + gap), y: gy + CGFloat(j) * (cell + gap), width: cell, height: cell)).fill()
    } }
    // Stand
    NSColor.white.setFill()
    NSBezierPath(rect: NSRect(x: s / 2 - s * 0.035, y: s * 0.31, width: s * 0.07, height: s * 0.09)).fill()
    NSBezierPath(roundedRect: NSRect(x: s / 2 - s * 0.13, y: s * 0.285, width: s * 0.26, height: s * 0.03), xRadius: s * 0.015, yRadius: s * 0.015).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"
let set = NSTemporaryDirectory() + "AppIcon.iconset"
try? FileManager.default.removeItem(atPath: set)
try! FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: URL(fileURLWithPath: "\(set)/icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: URL(fileURLWithPath: "\(set)/icon_\(base)x\(base)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set, "-o", out]
try! p.run(); p.waitUntilExit()
print("wrote", out)
