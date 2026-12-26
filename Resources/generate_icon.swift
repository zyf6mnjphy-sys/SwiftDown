import AppKit
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <iconset_dir> [chrome_icons_dir]\n", stderr)
    exit(1)
}

let iconsetDir = URL(fileURLWithPath: CommandLine.arguments[1])
let chromeDir = CommandLine.arguments.count >= 3 ? URL(fileURLWithPath: CommandLine.arguments[2]) : nil

try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
if let chromeDir {
    try FileManager.default.createDirectory(at: chromeDir, withIntermediateDirectories: true)
}

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.23
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colors = [
        CGColor(red: 0.08, green: 0.56, blue: 0.98, alpha: 1.0),
        CGColor(red: 0.04, green: 0.30, blue: 0.78, alpha: 1.0)
    ] as CFArray
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: rect.midX, y: rect.maxY),
        end: CGPoint(x: rect.midX, y: rect.minY),
        options: []
    )
    ctx.restoreGState()

    // Subtle glossy rim
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.25))
    ctx.setLineWidth(max(1, s * 0.015))
    ctx.strokePath()
    ctx.restoreGState()

    // Crisp download arrow + tray
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
    ctx.setLineWidth(max(1.5, s * 0.075))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let cx = s * 0.5
    // Vertical shaft
    ctx.move(to: CGPoint(x: cx, y: s * 0.74))
    ctx.addLine(to: CGPoint(x: cx, y: s * 0.38))
    ctx.strokePath()

    // Arrowhead
    ctx.move(to: CGPoint(x: cx - s * 0.16, y: s * 0.50))
    ctx.addLine(to: CGPoint(x: cx, y: s * 0.34))
    ctx.addLine(to: CGPoint(x: cx + s * 0.16, y: s * 0.50))
    ctx.strokePath()

    // Base tray
    ctx.move(to: CGPoint(x: cx - s * 0.22, y: s * 0.26))
    ctx.addLine(to: CGPoint(x: cx + s * 0.22, y: s * 0.26))
    ctx.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in sizes {
    try renderIcon(size: px).write(to: iconsetDir.appendingPathComponent(name))
}

if let chromeDir {
    for px in [16, 48, 128] {
        try renderIcon(size: px).write(to: chromeDir.appendingPathComponent("icon\(px).png"))
    }
}
