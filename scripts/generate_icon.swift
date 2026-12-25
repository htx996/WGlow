import AppKit
import CoreGraphics
import Foundation

let outputDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources"
let iconsetDir = "\(outputDir)/AppIcon.iconset"
let fm = FileManager.default

try? fm.removeItem(atPath: iconsetDir)
try fm.createDirectory(atPath: iconsetDir, withIntermediateDirectories: true)

func renderIcon(pixelSize: Int, scale: Int = 1) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    let pointSize = CGFloat(pixelSize) / CGFloat(scale)
    rep.size = NSSize(width: pointSize, height: pointSize)

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    if scale > 1 {
        ctx.scaleBy(x: 1.0 / CGFloat(scale), y: 1.0 / CGFloat(scale))
    }
    let s = CGFloat(pixelSize)

    // macOS app icon outer margin (~10% inset for native squircle alignment)
    let pad = s * 0.095
    let cardRect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let cornerRadius = cardRect.width * 0.225
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // Soft outer shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.04, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.setFillColor(NSColor(calibratedRed: 0.06, green: 0.07, blue: 0.11, alpha: 1.0).cgColor)
    ctx.addPath(cardPath)
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle card
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    // Base dark radial background
    let bgColors = [
        NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.19, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.09, alpha: 1.0).cgColor
    ] as CFArray
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            bgGrad,
            startCenter: CGPoint(x: s * 0.5, y: s * 0.55),
            startRadius: 0,
            endCenter: CGPoint(x: s * 0.5, y: s * 0.5),
            endRadius: s * 0.62,
            options: [.drawsAfterEndLocation]
        )
    }

    // Helper for soft radial Ambilight glow blobs
    func drawGlow(center: CGPoint, radius: CGFloat, color: NSColor, alpha: CGFloat) {
        let colors = [
            color.withAlphaComponent(alpha).cgColor,
            color.withAlphaComponent(alpha * 0.32).cgColor,
            color.withAlphaComponent(0.0).cgColor
        ] as CFArray
        if let g = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 0.45, 1.0]) {
            ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
        }
    }

    // Multi-color Ambilight edge glow behind the screen
    drawGlow(center: CGPoint(x: s * 0.25, y: s * 0.72), radius: s * 0.38, color: NSColor(calibratedRed: 1.00, green: 0.32, blue: 0.42, alpha: 1.0), alpha: 0.88) // Coral Red top-left
    drawGlow(center: CGPoint(x: s * 0.75, y: s * 0.72), radius: s * 0.38, color: NSColor(calibratedRed: 0.16, green: 0.82, blue: 1.00, alpha: 1.0), alpha: 0.90) // Cyan top-right
    drawGlow(center: CGPoint(x: s * 0.24, y: s * 0.28), radius: s * 0.38, color: NSColor(calibratedRed: 1.00, green: 0.68, blue: 0.16, alpha: 1.0), alpha: 0.82) // Amber bottom-left
    drawGlow(center: CGPoint(x: s * 0.76, y: s * 0.28), radius: s * 0.38, color: NSColor(calibratedRed: 0.62, green: 0.28, blue: 1.00, alpha: 1.0), alpha: 0.92) // Violet bottom-right

    // Subtle inner rim light
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.addPath(cardPath)
    ctx.strokePath()

    // Centered minimalist display bezel
    let screenW = s * 0.48
    let screenH = s * 0.32
    let screenRect = CGRect(x: (s - screenW) / 2, y: s * 0.39, width: screenW, height: screenH)
    let screenRadius = s * 0.042
    let screenPath = CGPath(roundedRect: screenRect, cornerWidth: screenRadius, cornerHeight: screenRadius, transform: nil)

    // Screen outer drop glow
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: s * 0.045, color: NSColor.black.withAlphaComponent(0.55).cgColor)
    ctx.setFillColor(NSColor(calibratedRed: 0.06, green: 0.07, blue: 0.10, alpha: 1.0).cgColor)
    ctx.addPath(screenPath)
    ctx.fillPath()
    ctx.restoreGState()

    // Screen interior gradient
    ctx.saveGState()
    ctx.addPath(screenPath)
    ctx.clip()
    let scrColors = [
        NSColor(calibratedRed: 0.14, green: 0.16, blue: 0.24, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.10, alpha: 1.0).cgColor
    ] as CFArray
    if let sg = CGGradient(colorsSpace: colorSpace, colors: scrColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            sg,
            start: CGPoint(x: screenRect.minX, y: screenRect.maxY),
            end: CGPoint(x: screenRect.maxX, y: screenRect.minY),
            options: []
        )
    }
    // Subtle diagonal glass highlight
    let highlight = CGMutablePath()
    highlight.move(to: CGPoint(x: screenRect.minX, y: screenRect.maxY))
    highlight.addLine(to: CGPoint(x: screenRect.minX + screenW * 0.56, y: screenRect.maxY))
    highlight.addLine(to: CGPoint(x: screenRect.minX + screenW * 0.24, y: screenRect.minY))
    highlight.addLine(to: CGPoint(x: screenRect.minX, y: screenRect.minY))
    highlight.closeSubpath()
    ctx.addPath(highlight)
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.06).cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    // Crisp rainbow LED border stroke around the screen
    ctx.saveGState()
    ctx.addPath(screenPath)
    ctx.setLineWidth(max(1.0, s * 0.015))
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rimColors = [
        NSColor(calibratedRed: 1.00, green: 0.38, blue: 0.45, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 1.00, green: 0.78, blue: 0.28, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.22, green: 0.90, blue: 1.00, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.72, green: 0.36, blue: 1.00, alpha: 1.0).cgColor
    ] as CFArray
    if let rg = CGGradient(colorsSpace: colorSpace, colors: rimColors, locations: [0.0, 0.33, 0.67, 1.0]) {
        ctx.drawLinearGradient(
            rg,
            start: CGPoint(x: screenRect.minX, y: screenRect.minY),
            end: CGPoint(x: screenRect.maxX, y: screenRect.maxY),
            options: []
        )
    }
    ctx.restoreGState()

    // Minimalist monitor stand (single transparency layer so neck + base blend seamlessly)
    let standW = s * 0.10
    let standH = s * 0.055
    let standRect = CGRect(x: (s - standW) / 2, y: screenRect.minY - standH - s * 0.008, width: standW, height: standH)
    let baseW = s * 0.22
    let baseH = s * 0.022
    let baseRect = CGRect(x: (s - baseW) / 2, y: standRect.minY - baseH * 0.4, width: baseW, height: baseH)

    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setFillColor(NSColor(calibratedWhite: 0.92, alpha: 1.0).cgColor)
    ctx.addPath(CGPath(roundedRect: standRect, cornerWidth: s * 0.012, cornerHeight: s * 0.012, transform: nil))
    ctx.fillPath()
    ctx.addPath(CGPath(roundedRect: baseRect, cornerWidth: baseH / 2, cornerHeight: baseH / 2, transform: nil))
    ctx.fillPath()
    ctx.endTransparencyLayer()

    // Small glowing LED dots floating around the monitor frame (iconic Ambilight nod)
    let dotRadius = max(1.0, s * 0.014)
    let dotColors: [NSColor] = [
        NSColor(calibratedRed: 1.00, green: 0.42, blue: 0.48, alpha: 1.0),
        NSColor(calibratedRed: 1.00, green: 0.72, blue: 0.24, alpha: 1.0),
        NSColor(calibratedRed: 0.36, green: 0.94, blue: 0.65, alpha: 1.0),
        NSColor(calibratedRed: 0.24, green: 0.84, blue: 1.00, alpha: 1.0),
        NSColor(calibratedRed: 0.72, green: 0.38, blue: 1.00, alpha: 1.0)
    ]
    let topDots = 5
    let gap = s * 0.052
    for i in 0..<topDots {
        let t = CGFloat(i) / CGFloat(topDots - 1)
        let x = screenRect.minX + s * 0.04 + t * (screenW - s * 0.08)
        let y = screenRect.maxY + gap
        let c = dotColors[i % dotColors.count]
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: s * 0.025, color: c.cgColor)
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.fillEllipse(in: CGRect(x: x - dotRadius, y: y - dotRadius, width: dotRadius * 2, height: dotRadius * 2))
        ctx.restoreGState()
    }

    ctx.restoreGState() // end card clip
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let specs: [(String, String, Int)] = [
    ("icon_16x16.png", "icp4", 16),
    ("icon_16x16@2x.png", "ic11", 32),
    ("icon_32x32.png", "icp5", 32),
    ("icon_32x32@2x.png", "ic12", 64),
    ("icon_128x128.png", "ic07", 128),
    ("icon_128x128@2x.png", "ic13", 256),
    ("icon_256x256.png", "ic08", 256),
    ("icon_256x256@2x.png", "ic14", 512),
    ("icon_512x512.png", "ic09", 512),
    ("icon_512x512@2x.png", "ic10", 1024)
]

func appendBEU32(_ data: inout Data, _ value: UInt32) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

var icnsBody = Data()
for (name, ostype, px) in specs {
    let rep = renderIcon(pixelSize: px, scale: 1)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode \(name)")
    }
    icnsBody.append(contentsOf: ostype.utf8)
    appendBEU32(&icnsBody, UInt32(8 + png.count))
    icnsBody.append(png)
    if px == 1024 {
        try png.write(to: URL(fileURLWithPath: "\(outputDir)/AppIcon-1024.png"))
    }
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendBEU32(&icns, UInt32(8 + icnsBody.count))
icns.append(icnsBody)
let icnsPath = "\(outputDir)/AppIcon.icns"
try icns.write(to: URL(fileURLWithPath: icnsPath))
try? fm.removeItem(atPath: iconsetDir)

print("Generated \(icnsPath) (\(icns.count) bytes)")
