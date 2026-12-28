import Foundation
import Testing
@testable import HyperionCore

@Suite("Experimental HDR tone mapper")
struct HDRToneMapperTests {
    private func packed(_ r: UInt32, _ g: UInt32, _ b: UInt32) -> UInt32 {
        (3 << 30) | (r << 20) | (g << 10) | b
    }

    @Test("ST 2084 decoding matches known black, mid and peak reference values")
    func pqDecode() {
        #expect(HDRToneMapper.luminanceNits(pqCode: 0) == 0)
        #expect(abs(HDRToneMapper.luminanceNits(pqCode: 512) - 92.7) < 2)
        #expect(abs(HDRToneMapper.luminanceNits(pqCode: 1023) - 10000) < 0.01)
    }

    @Test("Tone curve preserves neutral and increasing luminance")
    func neutralMonotonic() {
        var previous: UInt8 = 0
        for i in UInt32(0)...1023 {
            let (r, g, b) = HDRToneMapper.mapPacked(packed(i, i, i))
            #expect(r == g && g == b)
            #expect(r >= previous)
            previous = r
        }
        #expect(HDRToneMapper.compressLuminance(1000) > HDRToneMapper.compressLuminance(203))
        #expect(HDRToneMapper.compressLuminance(10000) < 1)
    }

    @Test func repeatedPixelsPreserveAllRGBBitsAndResetAcrossFrames() {
        let words = [UInt32.max, 0, 0, packed(470, 502, 390), packed(470, 502, 390) & 0x3fff_ffff,
                     packed(471, 502, 390), packed(471, 503, 390), packed(471, 503, 391), 0]
        for (gain, blend) in [(1.0, 0.0), (0.72, 0.41), (1.31, 1.0)] {
            var mapper = HDRToneMapper.PixelMapper(exposure: gain, sdrBlend: blend)
            for word in words {
                #expect(mapper.map(word) == HDRToneMapper.mapFloat(word, exposure: gain, sdrBlend: blend))
            }
        }
    }

    @Test func automaticExposureTracksHighlightsEvenWithAdaptiveToggleOff() throws {
        let processor = ImageProcessor()
        let frame = Array(repeating: packed(850, 850, 850), count: 16*16)
        try frame.withUnsafeBytes { bytes in
            let address = try #require(bytes.baseAddress)
            let mapping = processor.pqMapping(base: address, width: 16, height: 16,
                                              stride: 64, adaptive: false, automatic: true)
            #expect(processor.detectedHDR && mapping.blend == 0 && mapping.exposure < 1)
            #expect(processor.hdrBGRAScratch.isEmpty && processor.hdrFloat.isEmpty)
            let fixed = processor.pqMapping(base: address, width: 16, height: 16,
                                            stride: 64, adaptive: false, automatic: false)
            #expect(fixed.exposure == 1 && fixed.blend == 0)
        }
    }

    @Test("Packed RGB channels and row padding are interpreted correctly")
    func packedChannels() {
        let red = HDRToneMapper.mapPacked(packed(650, 0, 0))
        let blue = HDRToneMapper.mapPacked(packed(0, 0, 650))
        #expect(red.0 > red.1 && red.0 > red.2)
        #expect(blue.2 > blue.0 && blue.2 > blue.1)
        let words = [packed(650, 0, 0).littleEndian, 0, packed(0, 0, 650).littleEndian, 0]
        var pixels = [UInt8]()
        let success = words.withUnsafeBytes { raw in
            HDRToneMapper.convertToBGRA(baseAddress: raw.baseAddress!, width: 1, height: 2, bytesPerRow: 8, into: &pixels)
        }
        #expect(success)
        #expect(pixels == [red.2, red.1, red.0, 255, blue.2, blue.1, blue.0, 255])
    }
}
