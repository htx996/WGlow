import Foundation
import Testing
@testable import HyperionCore

@Suite("HyperionCore Tests")
struct HyperionCoreTests {
    // MARK: - FlatBuffers Structural Reader Helpers

    private func readBEU32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private func readLEU16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readLEU32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func readLEI32(_ data: Data, at offset: Int) -> Int32 {
        Int32(bitPattern: readLEU32(data, at: offset))
    }

    private func tableFieldPos(_ buf: Data, tablePos: Int, slot: Int) -> Int? {
        let soffset = Int(readLEI32(buf, at: tablePos))
        let vtablePos = tablePos - soffset
        let vtSize = Int(readLEU16(buf, at: vtablePos))
        let entry = vtablePos + 4 + slot * 2
        guard entry + 2 <= vtablePos + vtSize else { return nil }
        let rel = Int(readLEU16(buf, at: entry))
        return rel == 0 ? nil : tablePos + rel
    }

    private func readString(_ buf: Data, fieldPos: Int) -> String {
        let strPos = fieldPos + Int(readLEU32(buf, at: fieldPos))
        let len = Int(readLEU32(buf, at: strPos))
        let start = strPos + 4
        return String(data: buf.subdata(in: start..<(start + len)), encoding: .utf8)!
    }

    // MARK: - FlatBuffers Tests

    @Test("Encode Register matches hyperion_request.fbs")
    func encodeRegisterMatchesSchema() throws {
        let framed = HyperionFlatBufferCodec.encodeRegister(origin: "HyperionSwift", priority: 120)
        #expect(framed.count > 16)

        let declaredLen = Int(readBEU32(framed, at: 0))
        let payload = framed.subdata(in: 4..<framed.count)
        #expect(declaredLen == payload.count)

        let rootPos = Int(readLEU32(payload, at: 0))
        let cmdTypePos = try #require(tableFieldPos(payload, tablePos: rootPos, slot: 0))
        #expect(payload[cmdTypePos] == HyperionFlatBufferCodec.CommandType.register.rawValue)

        let cmdFieldPos = try #require(tableFieldPos(payload, tablePos: rootPos, slot: 1))
        let registerPos = cmdFieldPos + Int(readLEU32(payload, at: cmdFieldPos))
        let originFieldPos = try #require(tableFieldPos(payload, tablePos: registerPos, slot: 0))
        #expect(readString(payload, fieldPos: originFieldPos) == "HyperionSwift")

        let priorityFieldPos = try #require(tableFieldPos(payload, tablePos: registerPos, slot: 1))
        #expect(readLEI32(payload, at: priorityFieldPos) == 120)
    }

    @Test("Encode RawImage matches hyperion_request.fbs")
    func encodeRawImageMatchesSchema() throws {
        let width = 4
        let height = 2
        let pixels = Data((0..<(width * height * 3)).map { UInt8($0 * 7) })
        let builder = FlatBufferBuilder(initialSize: 128)
        let framed = HyperionFlatBufferCodec.encodeRawImage(
            rgbData: pixels,
            width: Int32(width),
            height: Int32(height),
            duration: 500,
            builder: builder
        )

        let declaredLen = Int(readBEU32(framed, at: 0))
        let payload = framed.subdata(in: 4..<framed.count)
        #expect(declaredLen == payload.count)

        let rootPos = Int(readLEU32(payload, at: 0))
        let cmdTypePos = try #require(tableFieldPos(payload, tablePos: rootPos, slot: 0))
        #expect(payload[cmdTypePos] == HyperionFlatBufferCodec.CommandType.image.rawValue)

        let cmdField = try #require(tableFieldPos(payload, tablePos: rootPos, slot: 1))
        let imagePos = cmdField + Int(readLEU32(payload, at: cmdField))
        let imgTypePos = try #require(tableFieldPos(payload, tablePos: imagePos, slot: 0))
        #expect(payload[imgTypePos] == HyperionFlatBufferCodec.ImageType.rawImage.rawValue)

        let durationPos = try #require(tableFieldPos(payload, tablePos: imagePos, slot: 2))
        #expect(readLEI32(payload, at: durationPos) == 500)

        let rawField = try #require(tableFieldPos(payload, tablePos: imagePos, slot: 1))
        let rawImagePos = rawField + Int(readLEU32(payload, at: rawField))
        let vecField = try #require(tableFieldPos(payload, tablePos: rawImagePos, slot: 0))
        let vecPos = vecField + Int(readLEU32(payload, at: vecField))
        let vecLen = Int(readLEU32(payload, at: vecPos))
        #expect(vecLen == pixels.count)
        #expect(payload.subdata(in: (vecPos + 4)..<(vecPos + 4 + vecLen)) == pixels)

        let wPos = try #require(tableFieldPos(payload, tablePos: rawImagePos, slot: 1))
        let hPos = try #require(tableFieldPos(payload, tablePos: rawImagePos, slot: 2))
        #expect(readLEI32(payload, at: wPos) == Int32(width))
        #expect(readLEI32(payload, at: hPos) == Int32(height))
    }

    @Test("Decode Reply payload")
    func decodeReply() throws {
        let builder = FlatBufferBuilder(initialSize: 128)
        let errOffset = builder.createString("")
        builder.startTable(numFields: 3)
        builder.addOffset(slot: 0, targetOffset: errOffset)
        builder.addInt32(slot: 1, value: -1, defaultValue: -1)
        builder.addInt32(slot: 2, value: 120, defaultValue: -1)
        let root = builder.endTable()
        builder.finish(rootOffset: root)

        let reply = try #require(HyperionFlatBufferCodec.decodeReply(payload: builder.sizedData()))
        #expect(reply.isSuccess)
        #expect(reply.registered == 120)
    }

    // MARK: - ColorLUT & SmoothingEngine Tests

    @Test("ColorLUT applies black threshold, gamma, white balance, and brightness")
    func colorLUTCalibration() {
        let cal = ColorCalibrationConfig(
            brightness: 0.5,
            gammaRed: 1.0,
            gammaGreen: 2.0,
            gammaBlue: 1.0,
            gainRed: 1.0,
            gainGreen: 1.0,
            gainBlue: 0.5,
            saturation: 1.0,
            blackThreshold: 5
        )
        let lut = ColorLUT(calibration: cal)
        #expect(lut.transform(r: 4, g: 5, b: 2) == (0, 0, 0))
        // R: 255 * 1.0 * 0.5 = 128; B: 255 * 0.5 * 0.5 = 64
        let out = lut.transform(r: 255, g: 255, b: 255)
        #expect(out.0 == 128)
        #expect(out.1 == 128)
        #expect(out.2 == 64)
        // Mid gray green with gamma 2.0: (128/255)^2 * 0.5 * 255 ≈ 32
        let mid = lut.transform(r: 128, g: 128, b: 128)
        #expect(mid.0 == 64)
        #expect(mid.1 < mid.0)
    }

    @Test("SmoothingEngine converges smoothly over time")
    func smoothingEngineConvergence() throws {
        let engine = SmoothingEngine()
        let cfg = SmoothingConfig(enabled: true, timeMs: 100, updateFrequencyHz: 50, minOutputValue: 0)

        engine.setTarget([0, 0, 0])
        let start = try #require(engine.step(now: 1.0, config: cfg))
        #expect(start == [0, 0, 0])

        engine.setTarget([200, 100, 0])
        let mid = try #require(engine.step(now: 1.05, config: cfg))
        #expect(mid[0] > 40 && mid[0] < 150)
        #expect(mid[1] > 20 && mid[1] < 80)
        #expect(mid[2] == 0)

        let late = try #require(engine.step(now: 1.50, config: cfg))
        #expect(late[0] >= 195)
        #expect(late[1] >= 97)
    }

    // MARK: - ImageProcessor & BlackBorder Debounce Tests

    @Test("BGRA to RGB24 same-size fast path skips scaling")
    func bgraToRGBSameSizeFastPath() throws {
        let w = 4
        let h = 2
        var bgra = [UInt8](repeating: 0, count: w * h * 4)
        for i in stride(from: 0, to: bgra.count, by: 4) {
            bgra[i] = 15
            bgra[i + 1] = 25
            bgra[i + 2] = 235
            bgra[i + 3] = 255
        }

        let processor = ImageProcessor()
        let frame = try #require(bgra.withUnsafeBytes { raw in
            processor.processBGRA(
                baseAddress: raw.baseAddress!,
                srcWidth: w,
                srcHeight: h,
                srcBytesPerRow: w * 4,
                dstWidth: w,
                dstHeight: h
            )
        })

        #expect(frame.width == w)
        #expect(frame.height == h)
        #expect(frame.rgbData[0] == 235)
        #expect(frame.rgbData[1] == 25)
        #expect(frame.rgbData[2] == 15)
    }

    @Test("BlackBorderProcessor debounces transient borders")
    func blackBorderDebounce() {
        let proc = BlackBorderProcessor()
        let cfg = BlackBorderConfig(enabled: true, threshold: 12, consistentFrameCount: 3, maxInconsistentCount: 1)
        let letterbox = DetectedBorder(top: 5, bottom: 5, left: 0, right: 0)

        // 初始化后保护已经确定的无黑边状态；后续单帧异常不应切换。
        for _ in 0..<3 { #expect(proc.update(measured: .zero, config: cfg) == .zero) }
        #expect(proc.update(measured: letterbox, config: cfg) == .zero)
        #expect(proc.update(measured: letterbox, config: cfg) == .zero)
        // 连续第 3 帧确认后生效
        #expect(proc.update(measured: letterbox, config: cfg) == letterbox)

        // 偶发 1 帧无黑边不应闪烁回零
        #expect(proc.update(measured: .zero, config: cfg) == letterbox)
    }

    @Test("Black border detection finds letterbox bars")
    func blackBorderDetection() {
        let w = 20
        let h = 16
        var rgb = [UInt8](repeating: 200, count: w * h * 3)
        for y in [0, 1, 2, 13, 14, 15] {
            for x in 0..<w {
                let idx = (y * w + x) * 3
                rgb[idx] = 2
                rgb[idx + 1] = 3
                rgb[idx + 2] = 1
            }
        }
        let border = ImageProcessor.detectBlackBorder(
            rgb: rgb,
            width: w,
            height: h,
            config: BlackBorderConfig(enabled: true, threshold: 10, blurRemoveCnt: 0, maxBorderRatio: 0.35)
        )
        #expect(border.top == 3)
        #expect(border.bottom == 3)
        #expect(border.left == 0)
        #expect(border.right == 0)
    }

    @Test("Black border detector matches Hyperion.ng 5% default, subtitle wings, unknown dark hold, and ±1px hysteresis")
    func blackBorderHyperionCompatibility() {
        // 1. 默认阈值 13 (≈5%)，能自动识别轻微压缩发灰的电影黑边（如亮度 9-11）
        let def = BlackBorderConfig()
        #expect(def.threshold == 13)
        #expect(def.unknownFrameCount == 600)

        let w = 160
        let h = 90
        var movie = [UInt8](repeating: 180, count: w * h * 3)
        for y in 0..<h where y < 12 || y >= h - 12 {
            for x in 0..<w {
                let idx = (y * w + x) * 3
                movie[idx] = 10
                movie[idx + 1] = 11
                movie[idx + 2] = 9
            }
        }
        // 在底部黑边中间绘制亮白字幕（左右 16% 翼部仍为纯黑）
        for y in (h - 9)..<(h - 3) {
            for x in 42..<(w - 42) {
                let idx = (y * w + x) * 3
                movie[idx] = 245
                movie[idx + 1] = 245
                movie[idx + 2] = 245
            }
        }
        let detected = ImageProcessor.detectBlackBorder(rgb: movie, width: w, height: h, config: def)
        #expect(!detected.isUnknown)
        #expect(detected.top == 13)    // 12px + 1px blurRemoveCnt
        #expect(detected.bottom == 13) // 即使有字幕也对称补齐到 12+1
        #expect(detected.left == 0 && detected.right == 0)

        // 2. 全暗/极暗帧返回 .unknown，防抖器保持当前稳定黑边直到达到 unknownFrameCount
        let dark = [UInt8](repeating: 3, count: w * h * 3)
        let darkBorder = ImageProcessor.detectBlackBorder(rgb: dark, width: w, height: h, config: def)
        #expect(darkBorder.isUnknown)

        let proc = BlackBorderProcessor()
        let cfg = BlackBorderConfig(enabled: true, threshold: 13, consistentFrameCount: 3, maxInconsistentCount: 1, unknownFrameCount: 2)
        // 初始暗场不建立边界；首个有效画面立刻采用检测值。
        #expect(proc.update(measured: .unknown, config: cfg) == .zero)
        let locked = proc.update(measured: DetectedBorder(top: 13, bottom: 13), config: cfg)
        #expect(locked == DetectedBorder(top: 13, bottom: 13))
        #expect(proc.update(measured: DetectedBorder(top: 14, bottom: 13), config: cfg) == locked)
        #expect(proc.update(measured: DetectedBorder(top: 13, bottom: 12), config: cfg) == locked)

        // 1 帧暗场保持，第 2 帧达到 unknownFrameCount 后才清零
        #expect(proc.update(measured: .unknown, config: cfg) == locked)
        #expect(proc.update(measured: .unknown, config: cfg) == .zero)
    }

    // MARK: - WLED DDP & JSON API Tests

    @Test("WLED DDP packet chunking for 500 LEDs")
    func wledDDPPacketChunking() {
        let rgb = [UInt8](repeating: 128, count: 500 * 3)
        let packets = WLEDDDPProtocol.buildPackets(rgbBytes: rgb, sequence: 5)
        #expect(packets.count == 2)

        #expect(packets[0][0] == 0x40)
        #expect(packets[0][1] == 5)
        #expect(packets[0][2] == 0x0B)
        #expect(packets[0][3] == 0x01)
        #expect(readBEU32(packets[0], at: 4) == 0)
        #expect((UInt16(packets[0][8]) << 8 | UInt16(packets[0][9])) == 1440)
        #expect(packets[0].count == 10 + 1440)

        #expect(packets[1][0] == 0x41)
        #expect(readBEU32(packets[1], at: 4) == 1440)
        #expect((UInt16(packets[1][8]) << 8 | UInt16(packets[1][9])) == 60)
        #expect(packets[1].count == 10 + 60)
    }

    @Test("WLED edge sampling uses ColorLUT and produces expected byte count")
    func wledEdgeSamplingCount() {
        let w = 20
        let h = 10
        let rgb = Data(repeating: 255, count: w * h * 3)
        let layout = WLEDLayoutConfig(topCount: 10, rightCount: 5, bottomCount: 10, leftCount: 5, startOffset: 0, hardwareLEDCount: 0, blacklistStart: 0, blacklistCount: 0)
        let lut = ColorLUT(calibration: ColorCalibrationConfig(brightness: 0.5, gammaRed: 1.0, gammaGreen: 1.0, gammaBlue: 1.0, saturation: 1.0, blackThreshold: 0))
        let sampled = WLEDDDPProtocol.sampleEdgeLEDs(rgbData: rgb, width: w, height: h, layout: layout, lut: lut)
        #expect(sampled.count == 30 * 3)
        #expect(sampled[0] == 128)
    }

    @Test("WLED JSON device info parser extracts metadata and effects")
    func wledJSONParser() throws {
        let json: [String: Any] = [
            "state": [
                "on": true,
                "bri": 180,
                "seg": [["id": 0, "fx": 9]]
            ],
            "info": [
                "name": "Desk Strip",
                "ver": "0.14.4",
                "live": true,
                "lm": "DDP",
                "leds": ["count": 96]
            ],
            "effects": ["Solid", "Blink", "Breathe"]
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let info = try WLEDJSONClient.parseDeviceInfo(data: data)
        #expect(info.name == "Desk Strip")
        #expect(info.version == "0.14.4")
        #expect(info.ledCount == 96)
        #expect(info.isOn == true)
        #expect(info.brightness == 180)
        #expect(info.currentEffectID == 9)
        #expect(info.isLiveActive == true)
        #expect(info.effects.count == 3)
        #expect(info.effects[2].name == "Breathe")
    }

    // MARK: - Hyperion JSON-RPC & Multi-instance Config Tests

    @Test("JSON-RPC serverinfo parsers extract components, instances, effects, and adjustment")
    func jsonRPCServerInfoParsers() {
        let info: [String: Any] = [
            "components": [
                ["name": "LEDDEVICE", "enabled": true],
                ["name": "SMOOTHING", "enabled": false]
            ],
            "instance": [
                ["instance": 0, "friendly_name": "Desk", "running": true]
            ],
            "effects": [
                ["name": "Rainbow swirl"]
            ],
            "adjustment": [
                ["brightness": 85, "gammaRed": 2.2, "gammaGreen": 2.1, "gammaBlue": 2.0, "saturationGain": 1.2]
            ]
        ]

        let comps = HyperionJSONRPCClient.parseComponents(from: info)
        #expect(comps.count == 2)
        #expect(comps[0].name == "LEDDEVICE")
        #expect(comps[0].enabled == true)

        let instances = HyperionJSONRPCClient.parseInstances(from: info)
        #expect(instances.first?.friendlyName == "Desk")

        let effects = HyperionJSONRPCClient.parseEffects(from: info)
        #expect(effects.first?.name == "Rainbow swirl")

        let adj = HyperionJSONRPCClient.parseAdjustment(from: info)
        #expect(adj?.brightness == 85)
        #expect(adj?.gammaRed == 2.2)
    }

    @Test("Multi-instance AppConfig round-trips through JSON")
    func multiInstanceConfigRoundTrip() throws {
        let a = LEDInstanceConfig(name: "主屏 WLED", backendKind: .wled)
        let b = LEDInstanceConfig(name: "电视 Hyperion", isEnabled: false, backendKind: .hyperion)
        let cfg = AppConfig(autoStartCaptureOnLaunch: true, instances: [a, b], selectedInstanceID: b.id)

        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: encoded)
        #expect(decoded == cfg)
        #expect(decoded.instances.count == 2)
        #expect(decoded.selectedInstanceID == b.id)
    }

    @Test("WLEDLayoutConfig matches imported hyperion.db geometry and blacklist")
    func wledStartOffsetRotationAndLegacyDecode() throws {
        // Default layout copies exact hyperion.db setup: 30/18/30/18, bottomLeft clockwise offset 72 -> hmin=0.7667..0.8000
        let def = WLEDLayoutConfig()
        #expect(def.totalLEDs == 96)
        #expect(def.outputLEDCount == 120)
        #expect(def.startOffset == 72)
        #expect(def.hDepthRatio == 0.08)
        #expect(def.vDepthRatio == 0.05)

        let positions = WLEDDDPProtocol.orderedLEDPositions(layout: def)
        #expect(positions.count == 96)
        // LED #0 must be on bottom edge (y=1.0), center of [0.7667, 0.8000] = 0.7833...
        #expect(positions[0].y == 1.0)
        #expect(abs(positions[0].x - (23.5 / 30.0)) < 0.001)
        // LED #23 must be bottom-left corner [0.0000, 0.0333]
        #expect(positions[23].y == 1.0)
        #expect(abs(positions[23].x - (0.5 / 30.0)) < 0.001)

        // Blacklist padding: 96 mapped + 24 zeroed = 120 hardware LEDs (360 bytes)
        let rgb = Data(repeating: 255, count: 40 * 20 * 3)
        let lut = ColorLUT(calibration: ColorCalibrationConfig(brightness: 1.0, gammaRed: 1.0, gammaGreen: 1.0, gammaBlue: 1.0, saturation: 1.0, blackThreshold: 0))
        let out = WLEDDDPProtocol.sampleEdgeLEDs(rgbData: rgb, width: 40, height: 20, layout: def, lut: lut)
        #expect(out.count == 120 * 3)
        #expect(out[0] == 255)
        #expect(out[95 * 3] == 255)
        #expect(out[96 * 3] == 0 && out[119 * 3 + 2] == 0)

        // Explicit startOffset 0 in JSON stays 0
        let explicitJSON = #"{"topCount":4,"rightCount":2,"bottomCount":4,"leftCount":2,"startCorner":"topLeft","clockwise":true,"startOffset":0,"sampleDepthRatio":0.1,"hardwareLEDCount":0,"blacklistStart":0,"blacklistCount":0}"#
        let explicit = try JSONDecoder().decode(WLEDLayoutConfig.self, from: Data(explicitJSON.utf8))
        #expect(explicit.startOffset == 0)
        #expect(explicit.hDepthRatio == 0.1)
        #expect(explicit.vDepthRatio == 0.1)

        let base = WLEDDDPProtocol.orderedLEDPositions(layout: explicit)
        var shiftedLayout = explicit
        shiftedLayout.startOffset = 3
        let shifted = WLEDDDPProtocol.orderedLEDPositions(layout: shiftedLayout)
        #expect(shifted[0].baseIndex == 3)
        #expect(shifted[11].baseIndex == 2)
        #expect(shifted[0].x == base[3].x)

        // Start locator pattern marks #0 red, #1 green, #2 blue, last yellow
        let pat = WLEDDirectClient.buildStartLocatorPattern(totalLEDs: 12)
        #expect(pat.count == 36)
        #expect(pat[0] == 255 && pat[1] == 20 && pat[2] == 20)
        #expect(pat[3] == 20 && pat[4] == 255 && pat[5] == 20)
        #expect(pat[6] == 30 && pat[7] == 100 && pat[8] == 255)
        #expect(pat[33] == 255 && pat[34] == 200 && pat[35] == 0)
    }

    @Test("Zero-copy BGRA sampling matches RGB path byte-for-byte and detects letterbox bars")
    func zeroCopyBGRASamplingMatchesRGB() {
        let w = 40
        let h = 24
        var bgra = [UInt8](repeating: 0, count: w * h * 4)
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let isBar = (y < 3 || y >= h - 3)
                let r: UInt8 = isBar ? 2 : UInt8((x * 6) % 256)
                let g: UInt8 = isBar ? 1 : UInt8((y * 10) % 256)
                let b: UInt8 = isBar ? 3 : UInt8(((x + y) * 4) % 256)
                let bIdx = (y * w + x) * 4
                bgra[bIdx] = b; bgra[bIdx + 1] = g; bgra[bIdx + 2] = r; bgra[bIdx + 3] = 255
                let rIdx = (y * w + x) * 3
                rgb[rIdx] = r; rgb[rIdx + 1] = g; rgb[rIdx + 2] = b
            }
        }

        let border = bgra.withUnsafeBytes { raw in
            ImageProcessor.detectBlackBorderBGRA(
                baseAddress: raw.baseAddress!,
                width: w, height: h, bytesPerRow: w * 4,
                config: BlackBorderConfig(enabled: true, threshold: 5, blurRemoveCnt: 1, maxBorderRatio: 0.35)
            )
        }
        #expect(border.top == 4) // 3px 黑边 + 1px blurRemoveCnt 内缩去抗锯齿
        #expect(border.bottom == 4)
        #expect(border.left == 0)
        #expect(border.right == 0)

        let layout = WLEDLayoutConfig(topCount: 10, rightCount: 6, bottomCount: 10, leftCount: 6, startCorner: .bottomLeft, clockwise: true, startOffset: 7, hDepthRatio: 0.08, vDepthRatio: 0.05, hardwareLEDCount: 40, blacklistStart: 32, blacklistCount: 8)
        let lut = ColorLUT(calibration: ColorCalibrationConfig(brightness: 0.9, gammaRed: 2.2, gammaGreen: 2.2, gammaBlue: 2.2, saturation: 1.0, blackThreshold: 0))

        // 无黑边对比：BGRA 直采必须与 RGB 路径逐字节完全一致
        var directOut = [UInt8]()
        bgra.withUnsafeBytes { raw in
            WLEDDDPProtocol.sampleEdgeLEDsBGRA(
                baseAddress: raw.baseAddress!,
                srcWidth: w, srcHeight: h, bytesPerRow: w * 4,
                border: .zero, layout: layout, lut: lut, into: &directOut
            )
        }
        let rgbOut = WLEDDDPProtocol.sampleEdgeLEDs(rgbData: Data(rgb), width: w, height: h, layout: layout, lut: lut)
        #expect(directOut == rgbOut)
    }

    @Test("Edge locator pattern respects edge colors, startOffset, pulse, and blacklist")
    func edgeLocatorPatternAndCursor() {
        let layout = WLEDLayoutConfig(
            topCount: 6, rightCount: 4, bottomCount: 6, leftCount: 4,
            startCorner: .topLeft, clockwise: true, startOffset: 0,
            hardwareLEDCount: 24, blacklistStart: 18, blacklistCount: 6
        )
        let off = WLEDDirectClient.buildEdgeLocatorPattern(layout: layout, pulseOn: false)
        #expect(off.count == 24 * 3)
        // #0 is top boundary (red full)
        #expect(off[0] == 255 && off[1] == 25 && off[2] == 25)
        // #1 is top interior (dimmed red)
        #expect(off[3] == 153 && off[4] == 15 && off[5] == 15)
        // #6 is right boundary (green full)
        #expect(off[18] == 20 && off[19] == 235 && off[20] == 60)
        // #10 is bottom boundary (blue full)
        #expect(off[30] == 30 && off[31] == 110 && off[32] == 255)
        // #16 is left boundary (yellow full)
        #expect(off[48] == 255 && off[49] == 210 && off[50] == 0)
        // Blacklisted #18..#19 and padding #20..#23 must be off
        for i in 18..<24 {
            #expect(off[i * 3] == 0 && off[i * 3 + 1] == 0 && off[i * 3 + 2] == 0)
        }

        // pulseOn flashes #0 pure white
        let on = WLEDDirectClient.buildEdgeLocatorPattern(layout: layout, pulseOn: true)
        #expect(on[0] == 255 && on[1] == 255 && on[2] == 255)

        // Changing startOffset rotates physical colors immediately
        var shifted = layout
        shifted.startOffset = 6
        let sp = WLEDDirectClient.buildEdgeLocatorPattern(layout: shifted, pulseOn: false)
        #expect(sp[0] == 20 && sp[1] == 235 && sp[2] == 60) // right (green) moved to #0

        // Cursor pattern lights only target index pure white
        let cur = WLEDDirectClient.buildCursorLocatorPattern(outputLEDCount: 10, cursorIndex: 4)
        #expect(cur.count == 30)
        for i in 0..<10 {
            if i == 4 {
                #expect(cur[i * 3] == 255 && cur[i * 3 + 1] == 255 && cur[i * 3 + 2] == 255)
            } else {
                #expect(cur[i * 3] == 0 && cur[i * 3 + 1] == 0 && cur[i * 3 + 2] == 10)
            }
        }
    }

    @Test("Four-corner wizard computes CW/CCW layouts, offsets, and rejects invalid corner order")
    func cornerWizardMath() {
        // Real 120-LED clockwise monitor: 34/26/34/26, bottomLeft, offset 104
        let cw = WLEDDDPProtocol.computeLayoutFromCorners(
            topLeft: 42, topRight: 76, bottomRight: 102, bottomLeft: 16, ringLEDCount: 120
        )
        guard case .success(let cwRes) = cw else {
            Issue.record("Expected CW success, got \(cw)")
            return
        }
        #expect(cwRes.clockwise == true)
        #expect(cwRes.startCorner == .bottomLeft)
        #expect(cwRes.topCount == 34)
        #expect(cwRes.rightCount == 26)
        #expect(cwRes.bottomCount == 34)
        #expect(cwRes.leftCount == 26)
        #expect(cwRes.startOffset == 104)

        let cwLayout = WLEDLayoutConfig(
            topCount: cwRes.topCount, rightCount: cwRes.rightCount,
            bottomCount: cwRes.bottomCount, leftCount: cwRes.leftCount,
            startCorner: cwRes.startCorner, clockwise: cwRes.clockwise, startOffset: cwRes.startOffset,
            hardwareLEDCount: 120, blacklistStart: 0, blacklistCount: 0
        )
        let cwPos = WLEDDDPProtocol.orderedLEDPositions(layout: cwLayout)
        #expect(cwPos[16].edge == .left && cwPos[16].indexInEdge == 25)
        #expect(cwPos[42].edge == .top && cwPos[42].indexInEdge == 0)
        #expect(cwPos[76].edge == .right && cwPos[76].indexInEdge == 0)
        #expect(cwPos[102].edge == .bottom && cwPos[102].indexInEdge == 33)

        // Counter-clockwise wrap-around
        let ccw = WLEDDDPProtocol.computeLayoutFromCorners(
            topLeft: 104, topRight: 70, bottomRight: 44, bottomLeft: 10, ringLEDCount: 120
        )
        guard case .success(let ccwRes) = ccw else {
            Issue.record("Expected CCW success, got \(ccw)")
            return
        }
        #expect(ccwRes.clockwise == false)
        #expect(ccwRes.topCount == 34)
        #expect(ccwRes.rightCount == 26)
        #expect(ccwRes.bottomCount == 34)
        #expect(ccwRes.leftCount == 26)
        #expect(ccwRes.startOffset == 110)

        // Validation errors
        #expect(WLEDDDPProtocol.computeLayoutFromCorners(topLeft: 0, topRight: 1, bottomRight: 2, bottomLeft: 3, ringLEDCount: 3) == .failure(.invalidRingCount))
        #expect(WLEDDDPProtocol.computeLayoutFromCorners(topLeft: 0, topRight: 5, bottomRight: 10, bottomLeft: 20, ringLEDCount: 20) == .failure(.indexOutOfRange))
        #expect(WLEDDDPProtocol.computeLayoutFromCorners(topLeft: 0, topRight: 5, bottomRight: 5, bottomLeft: 15, ringLEDCount: 20) == .failure(.duplicateCorners))
        // Crossed bowtie order (TR and BR swapped)
        #expect(WLEDDDPProtocol.computeLayoutFromCorners(topLeft: 0, topRight: 10, bottomRight: 5, bottomLeft: 15, ringLEDCount: 20) == .failure(.invalidCornerOrder))

        // Tail overlap auto-trim: 120 hardware LEDs, 0..95 wrap 18/30/18/30, 96..119 overlap
        let tailTrim = WLEDDDPProtocol.computeLayoutFromCorners(
            topLeft: 18, topRight: 48, bottomRight: 66, bottomLeft: 0, ringLEDCount: 120
        )
        guard case .success(let ttRes) = tailTrim else {
            Issue.record("Expected tail auto-trim success, got \(tailTrim)")
            return
        }
        #expect(ttRes.clockwise == true)
        #expect(ttRes.topCount == 30 && ttRes.rightCount == 18 && ttRes.bottomCount == 30 && ttRes.leftCount == 18)
        #expect(ttRes.startOffset == 0)
        #expect(ttRes.blacklistStart == 96 && ttRes.blacklistCount == 24)
        #expect(ttRes.hardwareLEDCount == 120 && ttRes.autoTrimmedExcess == 24)

        // Tail overlap with shifted #0 (BL=10, TL=28, TR=58, BR=76, tail 96..119)
        let tailShifted = WLEDDDPProtocol.computeLayoutFromCorners(
            topLeft: 28, topRight: 58, bottomRight: 76, bottomLeft: 10, ringLEDCount: 120
        )
        guard case .success(let tsRes) = tailShifted else {
            Issue.record("Expected shifted tail auto-trim success, got \(tailShifted)")
            return
        }
        #expect(tsRes.topCount == 30 && tsRes.rightCount == 18 && tsRes.bottomCount == 30 && tsRes.leftCount == 18)
        #expect(tsRes.startOffset == 86)
        #expect(tsRes.blacklistStart == 96 && tsRes.blacklistCount == 24)

        // Head excess auto-trim: 0..23 unused lead-in, 24..119 wrap 18/30/18/30
        let headTrim = WLEDDDPProtocol.computeLayoutFromCorners(
            topLeft: 42, topRight: 72, bottomRight: 90, bottomLeft: 24, ringLEDCount: 120
        )
        guard case .success(let htRes) = headTrim else {
            Issue.record("Expected head auto-trim success, got \(headTrim)")
            return
        }
        #expect(htRes.topCount == 30 && htRes.rightCount == 18 && htRes.bottomCount == 30 && htRes.leftCount == 18)
        #expect(htRes.startOffset == 0)
        #expect(htRes.blacklistStart == 0 && htRes.blacklistCount == 24)

        // Explicit 5th point activeEnd overrides auto-trim even for asymmetric edge lengths
        let explicitEnd = WLEDDDPProtocol.computeLayoutFromCorners(
            topLeft: 18, topRight: 48, bottomRight: 66, bottomLeft: 0, ringLEDCount: 120, activeEnd: 99
        )
        guard case .success(let eeRes) = explicitEnd else {
            Issue.record("Expected explicit activeEnd success, got \(explicitEnd)")
            return
        }
        #expect(eeRes.topCount == 30 && eeRes.rightCount == 18 && eeRes.bottomCount == 34 && eeRes.leftCount == 18)
        #expect(eeRes.blacklistStart == 100 && eeRes.blacklistCount == 20 && eeRes.autoTrimmedExcess == 0)
    }

    @Test("Head and middle blacklists stay dark without consuming screen sample slots")
    func headAndMiddleBlacklistSkipWithoutShift() {
        let headLayout = WLEDLayoutConfig(
            topCount: 4, rightCount: 2, bottomCount: 4, leftCount: 2,
            startCorner: .topLeft, clockwise: true, startOffset: 0,
            hardwareLEDCount: 16, blacklistStart: 0, blacklistCount: 4
        )
        let active = WLEDDDPProtocol.activePhysicalIndices(layout: headLayout)
        #expect(active == Array(4..<16))

        let pat = WLEDDirectClient.buildEdgeLocatorPattern(layout: headLayout, pulseOn: true)
        #expect(pat.count == 16 * 3)
        // Head 0..3 stay black
        for i in 0..<4 {
            #expect(pat[i * 3] == 0 && pat[i * 3 + 1] == 0 && pat[i * 3 + 2] == 0)
        }
        // First mapped LED (#4) pulses white
        #expect(pat[4 * 3] == 255 && pat[4 * 3 + 1] == 255 && pat[4 * 3 + 2] == 255)
        // Last mapped LED (#15) is left edge boundary (yellow)
        #expect(pat[15 * 3] == 255 && pat[15 * 3 + 1] == 210 && pat[15 * 3 + 2] == 0)

        // Middle blacklist: 12 active LEDs with 2 blacklisted at 5..6 => total 14 hardware LEDs
        let midLayout = WLEDLayoutConfig(
            topCount: 4, rightCount: 2, bottomCount: 4, leftCount: 2,
            startCorner: .topLeft, clockwise: true, startOffset: 0,
            hardwareLEDCount: 14, blacklistStart: 5, blacklistCount: 2
        )
        let midPat = WLEDDirectClient.buildEdgeLocatorPattern(layout: midLayout, pulseOn: false)
        #expect(midPat[5 * 3] == 0 && midPat[5 * 3 + 1] == 0 && midPat[5 * 3 + 2] == 0)
        #expect(midPat[6 * 3] == 0 && midPat[6 * 3 + 1] == 0 && midPat[6 * 3 + 2] == 0)
        // sampleIdx 5 (right edge LED #1, green) lands right on physical #7 without being dropped
        #expect(midPat[7 * 3] == 20 && midPat[7 * 3 + 1] == 235 && midPat[7 * 3 + 2] == 60)

        // BGRA zero-copy path matches RGB path for head blacklist too
        let w = 24, h = 16
        var bgra = [UInt8](repeating: 0, count: w * h * 4)
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let r = UInt8((x * 10) % 256), g = UInt8((y * 14) % 256), b = UInt8(((x + y) * 7) % 256)
                let bi = (y * w + x) * 4; bgra[bi] = b; bgra[bi + 1] = g; bgra[bi + 2] = r; bgra[bi + 3] = 255
                let ri = (y * w + x) * 3; rgb[ri] = r; rgb[ri + 1] = g; rgb[ri + 2] = b
            }
        }
        let lut = ColorLUT(calibration: ColorCalibrationConfig(brightness: 1, gammaRed: 1, gammaGreen: 1, gammaBlue: 1, saturation: 1, blackThreshold: 0))
        var bgraOut = [UInt8]()
        bgra.withUnsafeBytes { raw in
            WLEDDDPProtocol.sampleEdgeLEDsBGRA(baseAddress: raw.baseAddress!, srcWidth: w, srcHeight: h, bytesPerRow: w * 4, border: .zero, layout: headLayout, lut: lut, into: &bgraOut)
        }
        let rgbOut = WLEDDDPProtocol.sampleEdgeLEDs(rgbData: Data(rgb), width: w, height: h, layout: headLayout, lut: lut)
        #expect(bgraOut == rgbOut)
        #expect(bgraOut[0..<12].allSatisfy { $0 == 0 })
    }

    @Test("Active start point automatically blacklists leading LEDs with or without trailing overlap")
    func activeStartAndCombinedBlacklists() {
        // Start from 3rd LED (0-based index 2), no tail overlap => blacklistStart=0, blacklistCount=2, leadingBlacklistCount=0
        let startOnly = WLEDDDPProtocol.computeLayoutFromCorners(
            topLeft: 20, topRight: 50, bottomRight: 68, bottomLeft: 2, ringLEDCount: 98, activeStart: 2
        )
        guard case .success(let soRes) = startOnly else {
            Issue.record("Expected startOnly success, got \(startOnly)")
            return
        }
        #expect(soRes.topCount == 30 && soRes.rightCount == 18 && soRes.bottomCount == 30 && soRes.leftCount == 18)
        #expect(soRes.startOffset == 0)
        #expect(soRes.leadingBlacklistCount == 0 && soRes.blacklistStart == 0 && soRes.blacklistCount == 2)

        // Start from 3rd LED (index 2) AND end at index 97 on 120-LED strip => head 0..1 AND tail 98..119 off
        let both = WLEDDDPProtocol.computeLayoutFromCorners(
            topLeft: 20, topRight: 50, bottomRight: 68, bottomLeft: 2, ringLEDCount: 120, activeStart: 2, activeEnd: 97
        )
        guard case .success(let bRes) = both else {
            Issue.record("Expected both success, got \(both)")
            return
        }
        #expect(bRes.topCount == 30 && bRes.rightCount == 18 && bRes.bottomCount == 30 && bRes.leftCount == 18)
        #expect(bRes.startOffset == 0)
        #expect(bRes.leadingBlacklistCount == 2 && bRes.blacklistStart == 98 && bRes.blacklistCount == 22)

        // Start from 3rd LED (index 2) with auto-trimmed tail overlap (no activeEnd specified)
        let startAutoTail = WLEDDDPProtocol.computeLayoutFromCorners(
            topLeft: 20, topRight: 50, bottomRight: 68, bottomLeft: 2, ringLEDCount: 120, activeStart: 2
        )
        guard case .success(let stRes) = startAutoTail else {
            Issue.record("Expected startAutoTail success, got \(startAutoTail)")
            return
        }
        #expect(stRes.topCount == 30 && stRes.rightCount == 18 && stRes.bottomCount == 30 && stRes.leftCount == 18)
        #expect(stRes.leadingBlacklistCount == 2 && stRes.blacklistStart == 98 && stRes.blacklistCount == 22 && stRes.autoTrimmedExcess == 22)

        // Verify combined head+tail blacklists keep 0..1 and 98..119 dark while mapping 2..97 identically
        let layout = WLEDLayoutConfig(
            topCount: bRes.topCount, rightCount: bRes.rightCount,
            bottomCount: bRes.bottomCount, leftCount: bRes.leftCount,
            startCorner: bRes.startCorner, clockwise: bRes.clockwise, startOffset: bRes.startOffset,
            hardwareLEDCount: 120, blacklistStart: 98, blacklistCount: 22, leadingBlacklistCount: 2
        )
        #expect(WLEDDDPProtocol.activePhysicalIndices(layout: layout) == Array(2...97))
        let pat = WLEDDirectClient.buildEdgeLocatorPattern(layout: layout, pulseOn: true)
        #expect(pat[0..<6].allSatisfy { $0 == 0 })
        #expect(pat[2 * 3] == 255 && pat[2 * 3 + 1] == 255 && pat[2 * 3 + 2] == 255) // #2 pulses white
        #expect(pat[(98 * 3)...].allSatisfy { $0 == 0 })

        // Reject corner outside activeStart..activeEnd
        #expect(WLEDDDPProtocol.computeLayoutFromCorners(
            topLeft: 20, topRight: 50, bottomRight: 68, bottomLeft: 1, ringLEDCount: 120, activeStart: 2, activeEnd: 97
        ) == .failure(.indexOutOfRange))
    }

    @Test("WLED discovery parser accepts WLED /json/info, rejects non-WLED JSON, and sorts IPv4 numerically")
    func wledDiscoveryParserAndSort() {
        let validJSON = #"{"ver":"0.16.1","brand":"WLED","name":"Desk Strip","ip":"192.168.2.45","mac":"aabbccddeeff","udpport":21324,"leds":{"count":120}}"#
        let parsed = WLEDDiscoveryService.parseInfoResponse(data: Data(validJSON.utf8), fallbackHost: "192.168.2.99", httpPort: 80)
        #expect(parsed?.host == "192.168.2.45")
        #expect(parsed?.name == "Desk Strip")
        #expect(parsed?.version == "0.16.1")
        #expect(parsed?.ledCount == 120)
        #expect(parsed?.ddpPort == 4048)

        // Nested /json format fallback
        let nestedJSON = #"{"info":{"ver":"0.15.0","arch":"esp32","name":"TV","leds":{"count":60}}}"#
        let nested = WLEDDiscoveryService.parseInfoResponse(data: Data(nestedJSON.utf8), fallbackHost: "192.168.2.10", httpPort: 80)
        #expect(nested?.host == "192.168.2.10")
        #expect(nested?.name == "TV")
        #expect(nested?.ledCount == 60)

        // Router / generic HTTP JSON must be rejected
        let routerJSON = #"{"name":"Router","version":"1.2.3","model":"AX3000"}"#
        #expect(WLEDDiscoveryService.parseInfoResponse(data: Data(routerJSON.utf8), fallbackHost: "192.168.2.1") == nil)

        // Numeric IPv4 ordering
        let sorted = ["192.168.2.100", "192.168.2.2", "192.168.2.31"].sorted(by: WLEDDiscoveryService.compareHosts)
        #expect(sorted == ["192.168.2.2", "192.168.2.31", "192.168.2.100"])
    }

    @Test("AppConfig export/import round-trips full state, repairs IDs, and rejects invalid payloads")
    func configExportImportRoundTripAndValidation() throws {
        var inst = LEDInstanceConfig(name: "Main Monitor", isEnabled: true, backendKind: .wled)
        inst.wled.host = "192.168.2.31"
        inst.wled.layout.topCount = 34
        inst.wled.layout.rightCount = 26
        inst.wled.layout.bottomCount = 34
        inst.wled.layout.leftCount = 26
        inst.wled.layout.startOffset = 104
        inst.wled.layout.leadingBlacklistCount = 2
        inst.wled.layout.blacklistStart = 98
        inst.wled.layout.blacklistCount = 22
        let cfg = AppConfig(autoStartCaptureOnLaunch: true, instances: [inst], selectedInstanceID: inst.id)

        let data = try cfg.exportJSONData()
        let imported = try AppConfig.importJSONData(data)
        #expect(imported == cfg)

        // Legacy/partial backup missing leadingBlacklistCount & selectedInstanceID falls back safely
        let legacyJSON = #"{"autoStartCaptureOnLaunch":false,"instances":[{"id":"11111111-1111-1111-1111-111111111111","name":"Legacy","isEnabled":true,"backendKind":"wled","wled":{"host":"192.168.2.50","ddpPort":4048,"httpPort":80,"layout":{"topCount":20,"rightCount":10,"bottomCount":20,"leftCount":10,"startCorner":"bottomLeft","clockwise":true,"startOffset":0,"hardwareLEDCount":60,"blacklistStart":0,"blacklistCount":0}},"hyperion":{"host":"127.0.0.1","flatBufferPort":19400,"httpPort":8090,"useHTTPS":false,"origin":"WGlow","priority":120,"authToken":"","instanceID":0},"capture":{"targetWidth":320,"targetHeight":180,"maxFPS":25,"showsCursor":false,"crop":{"top":0,"bottom":0,"left":0,"right":0},"blackBorder":{"enabled":true,"threshold":10,"blurRemoveCnt":1,"maxBorderRatio":0.35,"consistentFrameCount":50,"maxInconsistentCount":10}},"calibration":{"brightness":1,"gammaRed":2.2,"gammaGreen":2.2,"gammaBlue":2.2,"gainRed":1,"gainGreen":1,"gainBlue":1,"saturation":1,"blackThreshold":0},"smoothing":{"enabled":false,"timeMs":140,"updateFrequencyHz":45,"minOutputValue":0}}]}"#
        let legacy = try AppConfig.importJSONData(Data(legacyJSON.utf8))
        #expect(legacy.instances[0].wled.layout.leadingBlacklistCount == 0)
        #expect(legacy.menuBarIconStyle == .monochrome)
        #expect(legacy.selectedInstanceID == legacy.instances[0].id)

        // Reject empty instances & malformed JSON
        let emptyJSON = #"{"autoStartCaptureOnLaunch":true,"instances":[]}"#
        #expect(throws: AppConfig.ConfigIOError.emptyInstances) {
            _ = try AppConfig.importJSONData(Data(emptyJSON.utf8))
        }
        #expect(throws: AppConfig.ConfigIOError.self) {
            _ = try AppConfig.importJSONData(Data("not json".utf8))
        }
    }

    @Test("DDPFrameGate suppresses duplicate static frames and emits periodic keepalive")
    func ddpFrameGateAndPacketReuse() {
        var gate = DDPFrameGate()
        #expect(gate.keepAliveInterval == 0.5)
        let frameA: [UInt8] = [10, 20, 30, 40, 50, 60]
        let frameB: [UInt8] = [11, 20, 30, 40, 50, 60]

        #expect(gate.shouldSend(frameA, now: 10.0) == true)
        #expect(gate.shouldSend(frameA, now: 10.1) == false)
        #expect(gate.shouldSend(frameA, now: 10.49) == false)
        #expect(gate.shouldSend(frameA, now: 10.51) == true) // keepalive fired
        #expect(gate.shouldSend(frameB, now: 10.55) == true) // content changed
        gate.reset()
        #expect(gate.shouldSend(frameB, now: 10.6) == true) // reset forces resend

        // DDP owns its finite realtime timeout; JSON must not pin live:true.
        let payload = WLEDJSONClient.resumeLiveStreamPayload()
        #expect(payload["on"] == nil)
        #expect(payload["lor"] as? Int == 0)
        #expect(payload["live"] == nil)
        let udpn = payload["udpn"] as? [String: Bool]
        #expect(udpn?["send"] == false && udpn?["recv"] == false)

        // Reusable writePacket matches buildPackets byte-for-byte
        let built = WLEDDDPProtocol.buildPackets(rgbBytes: frameA, sequence: 7)
        var reused = Data()
        WLEDDDPProtocol.writePacket(rgbBytes: frameA, offset: 0, length: frameA.count, sequence: 7, isLast: true, into: &reused)
        #expect(built.count == 1 && reused == built[0])

        // SmoothingEngine inout convergence reports didChange=false once settled
        let engine = SmoothingEngine()
        var out = [UInt8]()
        let cfg = SmoothingConfig(enabled: true, timeMs: 60, updateFrequencyHz: 45, minOutputValue: 0)
        engine.setTarget([100, 100, 100])
        let first = engine.step(now: 0.0, config: cfg, into: &out)
        #expect(first.hasData == true && first.didChange == true && out == [100, 100, 100])
        let second = engine.step(now: 0.05, config: cfg, into: &out)
        #expect(second.hasData == true && second.didChange == false)
    }
}

