import AppKit
import CoreGraphics
import Foundation

// Renders a super clean 660x400 @2x (1320x800) DMG installer background for WGlow
// - No outer rounded frames around icons (clean Apple-native aesthetic)
// - Soft pearl-silver atmospheric background so both dark WGlow icon & Finder black labels pop clearly
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/dmg_background.png"
let version = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "0.1.24"
let W = 1320
let H = 800
let colorSpace = CGColorSpaceCreateDeviceRGB()

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: W, pixelsHigh: H,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
rep.size = NSSize(width: 660, height: 400)

NSGraphicsContext.saveGraphicsState()
let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = nsCtx
let ctx = nsCtx.cgContext
ctx.scaleBy(x: 0.5, y: 0.5)
let w = CGFloat(W)
let h = CGFloat(H)

// 1. Clean soft pearl-silver gradient (ensures crisp readability for Finder's black icon labels)
let bgGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        NSColor(calibratedRed: 0.965, green: 0.972, blue: 0.990, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.895, green: 0.910, blue: 0.950, alpha: 1.0).cgColor
    ] as CFArray,
    locations: [0.0, 1.0]
)!
ctx.drawLinearGradient(
    bgGrad,
    start: CGPoint(x: w * 0.2, y: h),
    end: CGPoint(x: w * 0.8, y: 0),
    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
)

// 2. Very soft ambient color tint matching WGlow's gradient palette
func drawGlow(x: CGFloat, y: CGFloat, r: CGFloat, color: NSColor, alpha: CGFloat) {
    let cs = [color.withAlphaComponent(alpha).cgColor, color.withAlphaComponent(0.0).cgColor] as CFArray
    if let gr = CGGradient(colorsSpace: colorSpace, colors: cs, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(gr, startCenter: CGPoint(x: x, y: y), startRadius: 0, endCenter: CGPoint(x: x, y: y), endRadius: r, options: [])
    }
}

drawGlow(x: w * 0.26, y: h * 0.52, r: 420, color: NSColor(calibratedRed: 0.16, green: 0.72, blue: 1.00, alpha: 1.0), alpha: 0.16)
drawGlow(x: w * 0.50, y: h * 0.48, r: 340, color: NSColor(calibratedRed: 0.90, green: 0.34, blue: 0.78, alpha: 1.0), alpha: 0.11)
drawGlow(x: w * 0.74, y: h * 0.52, r: 400, color: NSColor(calibratedRed: 1.00, green: 0.58, blue: 0.24, alpha: 1.0), alpha: 0.14)

// 3. Clean glowing gradient arrow right between WGlow (175, 198) and Applications (485, 198) — NO boxes!
let arrowY = h - 198 * 2
let arrowStartX: CGFloat = 535
let arrowEndX: CGFloat = 785

let arrowPath = CGMutablePath()
arrowPath.move(to: CGPoint(x: arrowStartX, y: arrowY))
arrowPath.addLine(to: CGPoint(x: arrowEndX, y: arrowY))
arrowPath.move(to: CGPoint(x: arrowEndX - 24, y: arrowY + 20))
arrowPath.addLine(to: CGPoint(x: arrowEndX, y: arrowY))
arrowPath.addLine(to: CGPoint(x: arrowEndX - 24, y: arrowY - 20))

ctx.saveGState()
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.setLineWidth(9.0)
ctx.addPath(arrowPath)
ctx.replacePathWithStrokedPath()
ctx.clip()
let arrowGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        NSColor(calibratedRed: 0.12, green: 0.76, blue: 1.00, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.90, green: 0.28, blue: 0.68, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 1.00, green: 0.60, blue: 0.18, alpha: 1.0).cgColor
    ] as CFArray,
    locations: [0.0, 0.5, 1.0]
)!
ctx.drawLinearGradient(arrowGrad, start: CGPoint(x: arrowStartX, y: arrowY), end: CGPoint(x: arrowEndX, y: arrowY), options: [])
ctx.restoreGState()

// 4. Crisp dark typography
func drawCenteredText(_ text: String, centerY: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: color,
        .paragraphStyle: style
    ]
    let str = NSAttributedString(string: text, attributes: attrs)
    str.draw(in: CGRect(x: 40, y: centerY, width: w - 80, height: size * 1.6))
}

drawCenteredText("安装 WGlow", centerY: h - 102, size: 52, weight: .bold, color: NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.18, alpha: 1.0))
drawCenteredText("将 WGlow 拖入右侧 Applications 文件夹即可完成安装", centerY: h - 148, size: 25, weight: .regular, color: NSColor(calibratedRed: 0.28, green: 0.32, blue: 0.42, alpha: 1.0))
drawCenteredText("v\(version)  ·  macOS 14.0+  ·  原生 Apple Silicon 低功耗流光溢彩", centerY: 42, size: 20, weight: .medium, color: NSColor(calibratedRed: 0.42, green: 0.46, blue: 0.56, alpha: 1.0))

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("Failed to encode DMG background PNG")
}
try png.write(to: URL(fileURLWithPath: outPath))
print("Generated clean DMG background at \(outPath) (\(W)x\(H))")
