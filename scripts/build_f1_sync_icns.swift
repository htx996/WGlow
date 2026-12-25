import AppKit
import CoreGraphics
import Foundation

// Renders F1-Sync: pure flat non-metallic matte charcoal-indigo icon with matching
// 4-quadrant ambient colors diffusing outward AND displaying inside the screen,
// separated by a crisp thin dark bezel.
let outputDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources"
let colorSpace = CGColorSpaceCreateDeviceRGB()

func drawRadialGlow(_ ctx: CGContext, center: CGPoint, radius: CGFloat, color: NSColor, alpha: CGFloat) {
    let cs = [
        color.withAlphaComponent(alpha).cgColor,
        color.withAlphaComponent(alpha * 0.50).cgColor,
        color.withAlphaComponent(alpha * 0.14).cgColor,
        color.withAlphaComponent(0.0).cgColor
    ] as CFArray
    if let gr = CGGradient(colorsSpace: colorSpace, colors: cs, locations: [0.0, 0.34, 0.68, 1.0]) {
        ctx.drawRadialGradient(gr, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }
}

func drawFourCornerColors(_ ctx: CGContext, s: CGFloat, alpha: CGFloat, radiusScale: CGFloat) {
    // Exact F1 quadrant palette: coral-red TL, electric cyan TR, golden amber BL, violet BR
    drawRadialGlow(ctx, center: CGPoint(x: s * 0.27, y: s * 0.68), radius: s * radiusScale, color: NSColor(calibratedRed: 0.96, green: 0.30, blue: 0.36, alpha: 1.0), alpha: alpha)
    drawRadialGlow(ctx, center: CGPoint(x: s * 0.73, y: s * 0.68), radius: s * radiusScale, color: NSColor(calibratedRed: 0.08, green: 0.74, blue: 0.92, alpha: 1.0), alpha: alpha)
    drawRadialGlow(ctx, center: CGPoint(x: s * 0.27, y: s * 0.32), radius: s * radiusScale, color: NSColor(calibratedRed: 0.97, green: 0.66, blue: 0.18, alpha: 1.0), alpha: alpha)
    drawRadialGlow(ctx, center: CGPoint(x: s * 0.73, y: s * 0.32), radius: s * radiusScale, color: NSColor(calibratedRed: 0.50, green: 0.26, blue: 0.92, alpha: 1.0), alpha: alpha)
}

func renderIcon(pixelSize: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixelSize, pixelsHigh: pixelSize,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    rep.size = NSSize(width: pixelSize, height: pixelSize)
    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    let s = CGFloat(pixelSize)

    // Native macOS squircle padding (~824 / 1024)
    let pad = s * 0.088
    let card = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let cardPath = CGPath(roundedRect: card, cornerWidth: card.width * 0.225, cornerHeight: card.height * 0.225, transform: nil)

    // Very soft native Dock shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.025, color: NSColor.black.withAlphaComponent(0.28).cgColor)
    ctx.setFillColor(NSColor(calibratedRed: 0.098, green: 0.110, blue: 0.155, alpha: 1.0).cgColor)
    ctx.addPath(cardPath)
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to outer squircle
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    // 1. Flat matte charcoal-indigo base (no metal, no texture)
    ctx.setFillColor(NSColor(calibratedRed: 0.098, green: 0.110, blue: 0.155, alpha: 1.0).cgColor)
    ctx.fill(card)

    // 2. Outward-diffusing 4-quadrant ambient light
    drawFourCornerColors(ctx, s: s, alpha: 0.92, radiusScale: 0.34)

    // 3. Thin crisp dark matte bezel rectangle
    let scrW = s * 0.49
    let scrH = s * 0.36
    let scrRect = CGRect(x: (s - scrW) / 2, y: (s - scrH) / 2, width: scrW, height: scrH)
    let scrRadius = s * 0.048
    let scrPath = CGPath(roundedRect: scrRect, cornerWidth: scrRadius, cornerHeight: scrRadius, transform: nil)

    ctx.saveGState()
    ctx.addPath(scrPath)
    ctx.setLineWidth(max(1.0, s * 0.024)) // crisp thin bezel border
    ctx.setStrokeColor(NSColor(calibratedRed: 0.055, green: 0.062, blue: 0.090, alpha: 1.0).cgColor)
    ctx.strokePath()
    ctx.restoreGState()

    // 4. Inner screen filled with the EXACT SAME synced 4-quadrant color field (slightly richer/brighter!)
    ctx.saveGState()
    ctx.addPath(scrPath)
    ctx.clip()
    // Base blend color inside screen so there are zero dark gaps
    ctx.setFillColor(NSColor(calibratedRed: 0.14, green: 0.16, blue: 0.24, alpha: 1.0).cgColor)
    ctx.fill(scrRect)
    drawFourCornerColors(ctx, s: s, alpha: 1.0, radiusScale: 0.36)
    // Extra subtle luminosity blend to make the "screen" feel cleanly lit relative to wall wash
    drawRadialGlow(ctx, center: CGPoint(x: s * 0.50, y: s * 0.50), radius: s * 0.30, color: .white, alpha: 0.10)
    ctx.restoreGState()

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let specs: [(String, Int)] = [
    ("icp4", 16),
    ("ic11", 32),
    ("icp5", 32),
    ("ic12", 64),
    ("ic07", 128),
    ("ic13", 256),
    ("ic08", 256),
    ("ic14", 512),
    ("ic09", 512),
    ("ic10", 1024)
]

func appendBEU32(_ data: inout Data, _ value: UInt32) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

var body = Data()
for (ostype, px) in specs {
    let png = renderIcon(pixelSize: px)
    body.append(contentsOf: ostype.utf8)
    appendBEU32(&body, UInt32(8 + png.count))
    body.append(png)
    if px == 1024 {
        try png.write(to: URL(fileURLWithPath: "\(outputDir)/AppIcon-1024.png"))
    }
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendBEU32(&icns, UInt32(8 + body.count))
icns.append(body)
try icns.write(to: URL(fileURLWithPath: "\(outputDir)/AppIcon.icns"))
print("Generated synced F1 AppIcon.icns (\(icns.count) bytes)")
