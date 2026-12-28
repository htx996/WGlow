import Testing
@testable import HyperionCore

@Suite("Black bars during an established stream")
struct LetterboxTransitionTests {
    let width = 320, height = 180
    let capture = CaptureConfig(blackBorder: .init(enabled: true, consistentFrameCount: 50))

    func image(top: Int = 0, bottom: Int = 0, sides: Int = 0) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in top..<(height-bottom) {
            for x in sides..<(width-sides) {
                bytes[(y * width + x) * 4 + 2] = 180
            }
        }
        return bytes
    }

    func measure(_ p: ImageProcessor, _ bytes: [UInt8], shared: Bool = false) -> DetectedBorder {
        bytes.withUnsafeBytes { buf in
            if shared {
                return p.processBGRA(baseAddress: buf.baseAddress!, srcWidth: width, srcHeight: height,
                    srcBytesPerRow: width*4, dstWidth: width, dstHeight: height,
                    blackBorder: capture.blackBorder)!.detectedBorder
            }
            return p.detectActiveBorder(baseAddress: buf.baseAddress!, width: width, height: height,
                                        bytesPerRow: width*4, config: capture)
        }
    }

    @Test(arguments: [0, 1, 2, 3])
    func noDarkFrameWhenBarsAppearAfterDesktop(phase: Int) {
        let p = ImageProcessor()
        let full = image(), film = image(top: 22, bottom: 22)
        for _ in 0..<(80+phase) { _ = measure(p, full) }
        let borders = (0..<60).map { _ in measure(p, film) }
        #expect(borders.allSatisfy { $0.top == 23 && $0.bottom == 23 })
    }

    @Test func temporaryBorderDoesNotBecomeSticky() {
        let full = image()
        for shared in [false, true] {
            let p = ImageProcessor()
            for _ in 0..<80 { _ = measure(p, full, shared: shared) }
            let sides = measure(p, image(sides: 30), shared: shared)
            #expect(sides.left == 31 && sides.right == 31)
            #expect(measure(p, full, shared: shared).isZero)
            #expect(measure(p, image(top: 22, bottom: 22), shared: shared).top == 23)
            #expect(measure(p, full, shared: shared).isZero)
            #expect(measure(p, image(top: 22), shared: shared).isZero)
            #expect(measure(p, image(top: 90, bottom: 90), shared: shared).isZero)
        }
    }

    // 320×180 video with the title, corner icons, transport buttons and seek bar
    // in the matte. Neither edge has clean wings. No screenshot pixels are stored.
    func controls(over frame: [UInt8], atEdge: Bool = false) -> [UInt8] {
        var result = frame
        func paint(_ xs: Range<Int>, _ ys: Range<Int>) {
            for y in ys {
                for x in xs { result[(y * width + x) * 4 + 1] = 220 }
            }
        }
        paint(10..<32, 2..<5)
        paint(290..<316, 2..<5)
        paint(3..<54, 173..<178)
        paint(277..<316, 173..<178)
        paint(3..<317, 170..<172)
        paint(3..<22, 167..<169)
        if atEdge { paint(30..<54, 0..<3) }
        return result
    }

    @Test(arguments: [false, true])
    func playerOverlayDoesNotMoveSamplingRegion(shared: Bool) {
        let film = image(top: 25, bottom: 25)
        let overlay = controls(over: film)
        let expected = DetectedBorder(top: 26, bottom: 26)
        let p = ImageProcessor()
        #expect(measure(p, overlay, shared: shared) == expected)
        p.resetBorderState()
        for _ in 0..<80 { _ = measure(p, film, shared: shared) }
        let shown = (0..<125).map { _ in measure(p, overlay, shared: shared) }
        #expect(shown.allSatisfy { $0 == expected })
        #expect(measure(p, film, shared: shared) == expected)
        let full = image()
        for _ in 0..<80 { _ = measure(p, full, shared: shared) }
        #expect(measure(p, full, shared: shared).isZero)
        #expect(measure(p, controls(over: film, atEdge: true), shared: shared) == expected)
    }

    @Test func playerControlsDoNotCreateFalseLetterboxing() {
        let p = ImageProcessor()
        #expect(measure(p, controls(over: image())).isZero)
        var scene = image(top: 25, bottom: 25)
        for y in 0..<height where y < 8 || y >= height - 8 {
            for x in 0..<width { scene[(y*width+x)*4+1] = 210 }
        }
        #expect(measure(p, scene).isZero)
        #expect(measure(p, controls(over: image(top: 25))).isZero)
        let film = image(top: 25, bottom: 25)
        p.resetBorderState()
        let stable = measure(p, film)
        for darkScene in [image(top: 32, bottom: 25), image(top: 25, bottom: 37),
                          image(top: 90, bottom: 90)] {
            let dark = controls(over: darkScene)
            for _ in 0..<100 { _ = measure(p, dark) }
            #expect(measure(p, dark) == stable)
        }
        let full = image()
        for _ in 0..<100 { _ = measure(p, full) }
        #expect(measure(p, full).isZero)
    }

    @Test func playerControlsDoNotChangeSampledLEDColors() {
        let layout = WLEDLayoutConfig(topCount: 35, rightCount: 18, bottomCount: 28, leftCount: 19,
            startCorner: .bottomLeft, clockwise: true, startOffset: 81, hardwareLEDCount: 120,
            blacklistStart: 100, blacklistCount: 20)
        let lut = ColorLUT(calibration: .init(gammaRed: 1, gammaGreen: 1, gammaBlue: 1))
        let frame = controls(over: image(top: 25, bottom: 25))
        let border = measure(ImageProcessor(), frame)
        var output = [UInt8]()
        frame.withUnsafeBytes { raw in
            WLEDDDPProtocol.sampleEdgeLEDsBGRA(baseAddress: raw.baseAddress!, srcWidth: width,
                srcHeight: height, bytesPerRow: width * 4, border: border, layout: layout,
                lut: lut, into: &output)
        }
        #expect(output.prefix(300).elementsEqual(Array(repeating: [UInt8(180), 0, 0], count: 100).joined()))
        #expect(output.suffix(60).allSatisfy { $0 == 0 })
    }

    @Test func playerControlsInPackedHDR() {
        let frame = controls(over: image(top: 25, bottom: 25))
        let stride = width+8
        var packed = [UInt32](repeating: 0, count: stride*height)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y*width+x)*4
                if frame[i+1] != 0 { packed[y*stride+x] = 540 << 10 }
                if frame[i+2] != 0 { packed[y*stride+x] = 460 << 20 }
            }
        }
        packed.withUnsafeBytes { raw in
            let border = ImageProcessor().detectActiveBorder(baseAddress: raw.baseAddress!,
                width: width, height: height, bytesPerRow: stride*4, config: capture, pqExposure: 0.8)
            #expect(border == DetectedBorder(top: 26, bottom: 26))
        }
    }
}
