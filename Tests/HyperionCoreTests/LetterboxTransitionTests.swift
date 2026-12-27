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
}
