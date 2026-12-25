import AppKit
import CoreGraphics
import Foundation

// Usage: swift build_f1_icns.swift <input.jpg> <output_dir>
guard CommandLine.arguments.count >= 3 else {
    fatalError("Usage: build_f1_icns.swift <input.jpg> <output_dir>")
}
let inputPath = CommandLine.arguments[1]
let outputDir = CommandLine.arguments[2]
let colorSpace = CGColorSpaceCreateDeviceRGB()

guard let srcNS = NSImage(contentsOfFile: inputPath),
      let srcCG = srcNS.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fatalError("Failed to load \(inputPath)")
}

let srcW = srcCG.width
let srcH = srcCG.height
var raw = [UInt8](repeating: 0, count: srcW * srcH * 4)
guard let rawCtx = CGContext(
    data: &raw, width: srcW, height: srcH,
    bitsPerComponent: 8, bytesPerRow: srcW * 4, space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fatalError("Failed to create raw context")
}
rawCtx.draw(srcCG, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))

// Sample background color from the 4 corners (uniform soft light-gray)
func px(_ x: Int, _ y: Int) -> (Int, Int, Int) {
    let i = (y * srcW + x) * 4
    return (Int(raw[i]), Int(raw[i + 1]), Int(raw[i + 2]))
}
let cSamples = [px(4, 4), px(srcW - 5, 4), px(4, srcH - 5), px(srcW - 5, srcH - 5)]
let bgR = cSamples.map(\.0).reduce(0, +) / 4
let bgG = cSamples.map(\.1).reduce(0, +) / 4
let bgB = cSamples.map(\.2).reduce(0, +) / 4

// Compute distance from background to find exact squircle bounds
func distFromBG(_ x: Int, _ y: Int) -> Double {
    let (r, g, b) = px(x, y)
    let dr = Double(r - bgR)
    let dg = Double(g - bgG)
    let db = Double(b - bgB)
    return sqrt(dr * dr + dg * dg + db * db)
}

var minX = srcW, maxX = 0, minY = srcH, maxY = 0
for y in 0..<srcH {
    for x in 0..<srcW {
        if distFromBG(x, y) > 40 {
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
        }
    }
}

print("Detected F1 squircle bounds: x=\(minX)...\(maxX) y=\(minY)...\(maxY) bg=(\(bgR),\(bgG),\(bgB))")

// Flood fill from outer edges to mark exterior background pixels (smooth anti-aliased threshold)
var visited = [Bool](repeating: false, count: srcW * srcH)
var queue = [(Int, Int)]()
queue.reserveCapacity(srcW * 4)

func enqueueIfBg(_ x: Int, _ y: Int) {
    guard x >= 0, x < srcW, y >= 0, y < srcH else { return }
    let idx = y * srcW + x
    guard !visited[idx] else { return }
    if distFromBG(x, y) < 85 {
        visited[idx] = true
        queue.append((x, y))
    }
}

for x in 0..<srcW {
    enqueueIfBg(x, 0)
    enqueueIfBg(x, srcH - 1)
}
for y in 0..<srcH {
    enqueueIfBg(0, y)
    enqueueIfBg(srcW - 1, y)
}

var head = 0
while head < queue.count {
    let (x, y) = queue[head]
    head += 1
    enqueueIfBg(x + 1, y)
    enqueueIfBg(x - 1, y)
    enqueueIfBg(x, y + 1)
    enqueueIfBg(x, y - 1)
}

// Clear exterior pixels & feather 1-2px edge so zero white fringe remains
for y in 0..<srcH {
    for x in 0..<srcW {
        let idx = y * srcW + x
        let p = idx * 4
        if visited[idx] {
            raw[p] = 0; raw[p + 1] = 0; raw[p + 2] = 0; raw[p + 3] = 0
        } else {
            // Soft edge de-fringe if adjacent to background
            let d = distFromBG(x, y)
            if d < 140 {
                var touchesBg = false
                for (dx, dy) in [(-1,0),(1,0),(0,-1),(0,1)] {
                    let nx = x + dx, ny = y + dy
                    if nx >= 0, nx < srcW, ny >= 0, ny < srcH, visited[ny * srcW + nx] {
                        touchesBg = true
                        break
                    }
                }
                if touchesBg {
                    let a = max(0.0, min(1.0, (d - 45.0) / 95.0))
                    raw[p] = UInt8(Double(raw[p]) * a)
                    raw[p + 1] = UInt8(Double(raw[p + 1]) * a)
                    raw[p + 2] = UInt8(Double(raw[p + 2]) * a)
                    raw[p + 3] = UInt8(Double(255) * a)
                }
            }
        }
    }
}

guard let cleanCG = rawCtx.makeImage() else {
    fatalError("Failed to make clean CGImage")
}

// Crop strictly to detected icon bounds and re-center in 1024x1024 with native macOS icon padding (824/1024)
let cropRect = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
guard let croppedCG = cleanCG.cropping(to: cropRect) else {
    fatalError("Failed to crop squircle")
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
    ctx.interpolationQuality = .high

    let s = CGFloat(pixelSize)
    // Native macOS squircle ratio: ~824 / 1024
    let innerSize = s * 0.824
    let origin = (s - innerSize) / 2.0
    let targetRect = CGRect(x: origin, y: origin, width: innerSize, height: innerSize)

    // Subtle crisp macOS Dock elevation shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.025, color: NSColor.black.withAlphaComponent(0.28).cgColor)
    ctx.draw(croppedCG, in: targetRect)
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
print("Wrote \(outputDir)/AppIcon.icns (\(icns.count) bytes)")
