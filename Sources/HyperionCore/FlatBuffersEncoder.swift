import Foundation

/// 零依赖、严格遵循 Google FlatBuffers 二进制规范的轻量构建器（Little-Endian）。
/// 专门用于构建 Hyperion.ng `hyperion_request.fbs` 协议消息。
public final class FlatBufferBuilder {
    private var bytes: [UInt8]
    private var head: Int
    private var minAlign: Int = 1
    private var currentVTable: [Int] = []
    private var objectStart: Int = 0
    private var finished: Bool = false

    public init(initialSize: Int = 1024) {
        let size = max(64, initialSize)
        self.bytes = [UInt8](repeating: 0, count: size)
        self.head = size
    }

    public func clear() {
        head = bytes.count
        minAlign = 1
        currentVTable.removeAll(keepingCapacity: true)
        objectStart = 0
        finished = false
    }

    /// 返回当前已写入位置相对于缓冲区末尾的偏移量（标准 FlatBuffers uoffset 坐标系）。
    public var currentOffset: Int {
        bytes.count - head
    }

    private func grow(additional: Int) {
        let needed = bytes.count - head + additional
        var newSize = bytes.count
        while newSize < needed {
            newSize *= 2
        }
        var newBytes = [UInt8](repeating: 0, count: newSize)
        let used = bytes.count - head
        let newHead = newSize - used
        newBytes.replaceSubrange(newHead..<newSize, with: bytes[head..<bytes.count])
        bytes = newBytes
        head = newHead
    }

    private func prep(size: Int, additionalBytes: Int) {
        if size > minAlign {
            minAlign = size
        }
        let used = bytes.count - head + additionalBytes
        let alignSize = ((~used) &+ 1) & (size - 1)
        if head < alignSize + size + additionalBytes {
            grow(additional: alignSize + size + additionalBytes)
        }
        if alignSize > 0 {
            head -= alignSize
            for i in head..<(head + alignSize) {
                bytes[i] = 0
            }
        }
    }

    private func writeRaw(_ value: UInt8) {
        head -= 1
        bytes[head] = value
    }

    private func writeRaw(_ value: UInt16) {
        var le = value.littleEndian
        head -= 2
        withUnsafeBytes(of: &le) { ptr in
            bytes.replaceSubrange(head..<(head + 2), with: ptr)
        }
    }

    private func writeRaw(_ value: UInt32) {
        var le = value.littleEndian
        head -= 4
        withUnsafeBytes(of: &le) { ptr in
            bytes.replaceSubrange(head..<(head + 4), with: ptr)
        }
    }

    private func writeRaw(_ value: Int32) {
        writeRaw(UInt32(bitPattern: value))
    }

    public func createString(_ string: String) -> Int {
        let utf8 = Array(string.utf8)
        prep(size: 1, additionalBytes: 1)
        writeRaw(UInt8(0)) // null terminator
        prep(size: 4, additionalBytes: utf8.count)
        if !utf8.isEmpty {
            head -= utf8.count
            bytes.replaceSubrange(head..<(head + utf8.count), with: utf8)
        }
        writeRaw(UInt32(utf8.count))
        return currentOffset
    }

    public func createByteVector(_ data: [UInt8]) -> Int {
        prep(size: 4, additionalBytes: data.count)
        if !data.isEmpty {
            head -= data.count
            bytes.replaceSubrange(head..<(head + data.count), with: data)
        }
        writeRaw(UInt32(data.count))
        return currentOffset
    }

    public func createByteVector(_ data: Data) -> Int {
        prep(size: 4, additionalBytes: data.count)
        if !data.isEmpty {
            head -= data.count
            data.copyBytes(to: &bytes[head], count: data.count)
        }
        writeRaw(UInt32(data.count))
        return currentOffset
    }

    public func createByteVector(baseAddress: UnsafeRawPointer, count: Int) -> Int {
        prep(size: 4, additionalBytes: count)
        if count > 0 {
            head -= count
            let src = UnsafeBufferPointer(start: baseAddress.assumingMemoryBound(to: UInt8.self), count: count)
            bytes.replaceSubrange(head..<(head + count), with: src)
        }
        writeRaw(UInt32(count))
        return currentOffset
    }

    public func startTable(numFields: Int) {
        currentVTable = [Int](repeating: 0, count: numFields)
        objectStart = currentOffset
    }

    public func addUInt8(slot: Int, value: UInt8, defaultValue: UInt8? = nil) {
        if let def = defaultValue, value == def { return }
        prep(size: 1, additionalBytes: 0)
        writeRaw(value)
        currentVTable[slot] = currentOffset
    }

    public func addInt32(slot: Int, value: Int32, defaultValue: Int32? = nil) {
        if let def = defaultValue, value == def { return }
        prep(size: 4, additionalBytes: 0)
        writeRaw(value)
        currentVTable[slot] = currentOffset
    }

    public func addOffset(slot: Int, targetOffset: Int) {
        guard targetOffset != 0 else { return }
        prep(size: 4, additionalBytes: 0)
        let relative = UInt32(currentOffset - targetOffset + 4)
        writeRaw(relative)
        currentVTable[slot] = currentOffset
    }

    public func endTable() -> Int {
        // 预留 table 头部的 4 字节 soffset（指向 vtable）
        prep(size: 4, additionalBytes: 0)
        writeRaw(Int32(0))
        let tablePos = currentOffset

        // 计算有效 vtable 槽位（去除尾部未使用的 0）
        var lastUsed = currentVTable.count - 1
        while lastUsed >= 0 && currentVTable[lastUsed] == 0 {
            lastUsed -= 1
        }
        let fieldCount = lastUsed + 1

        // 逆序写入各个 field 的相对偏移
        for i in stride(from: fieldCount - 1, through: 0, by: -1) {
            let fieldPos = currentVTable[i]
            let rel: UInt16 = fieldPos == 0 ? 0 : UInt16(tablePos - fieldPos)
            prep(size: 2, additionalBytes: 0)
            writeRaw(rel)
        }

        let objectSize = UInt16(tablePos - objectStart)
        let vtableSize = UInt16(4 + 2 * fieldCount)
        prep(size: 2, additionalBytes: 0)
        writeRaw(objectSize)
        prep(size: 2, additionalBytes: 0)
        writeRaw(vtableSize)

        let vtablePos = currentOffset

        // 回填 table 头部的 soffset = tableAddr - vtableAddr = vtablePos - tablePos
        let soffset = Int32(vtablePos - tablePos)
        let tableByteIndex = bytes.count - tablePos
        var le = soffset.littleEndian
        withUnsafeBytes(of: &le) { ptr in
            bytes.replaceSubrange(tableByteIndex..<(tableByteIndex + 4), with: ptr)
        }

        currentVTable.removeAll(keepingCapacity: true)
        return tablePos
    }

    public func finish(rootOffset: Int) {
        prep(size: minAlign, additionalBytes: 4)
        prep(size: 4, additionalBytes: 0)
        let rel = UInt32(currentOffset - rootOffset + 4)
        writeRaw(rel)
        finished = true
    }

    public func sizedData() -> Data {
        precondition(finished, "FlatBufferBuilder.finish(rootOffset:) must be called first.")
        return Data(bytes[head..<bytes.count])
    }

    /// 打包为 Hyperion.ng FlatBuffers TCP 帧：4 字节大端长度头 + FlatBuffer 负载。
    public func framedData() -> Data {
        let payload = sizedData()
        var packet = Data(capacity: 4 + payload.count)
        let len = UInt32(payload.count)
        packet.append(UInt8((len >> 24) & 0xFF))
        packet.append(UInt8((len >> 16) & 0xFF))
        packet.append(UInt8((len >> 8) & 0xFF))
        packet.append(UInt8(len & 0xFF))
        packet.append(payload)
        return packet
    }
}

/// Hyperion.ng `hyperion_request.fbs` 与 `hyperion_reply.fbs` 编解码器。
public enum HyperionFlatBufferCodec {
    public enum CommandType: UInt8 {
        case none = 0
        case color = 1
        case image = 2
        case clear = 3
        case register = 4
    }

    public enum ImageType: UInt8 {
        case none = 0
        case rawImage = 1
    }

    public struct Reply: Equatable, Sendable {
        public let error: String?
        public let video: Int32
        public let registered: Int32

        public var isSuccess: Bool {
            error == nil || error?.isEmpty == true
        }
    }

    /// 构造 `Register` 命令帧（4 字节大端长度头 + FlatBuffer）。
    public static func encodeRegister(origin: String, priority: Int32, builder: FlatBufferBuilder = FlatBufferBuilder(initialSize: 128)) -> Data {
        builder.clear()
        let originOffset = builder.createString(origin)
        builder.startTable(numFields: 2)
        builder.addOffset(slot: 0, targetOffset: originOffset)
        builder.addInt32(slot: 1, value: priority, defaultValue: 0)
        let registerOffset = builder.endTable()

        return finishRequest(commandType: .register, commandOffset: registerOffset, builder: builder)
    }

    /// 构造 `Image(RawImage)` 命令帧（RGB24 像素流）。
    public static func encodeRawImage(
        rgbData: Data,
        width: Int32,
        height: Int32,
        duration: Int32 = -1,
        builder: FlatBufferBuilder
    ) -> Data {
        builder.clear()
        let dataOffset = builder.createByteVector(rgbData)

        builder.startTable(numFields: 3)
        builder.addOffset(slot: 0, targetOffset: dataOffset)
        builder.addInt32(slot: 1, value: width, defaultValue: -1)
        builder.addInt32(slot: 2, value: height, defaultValue: -1)
        let rawImageOffset = builder.endTable()

        builder.startTable(numFields: 3)
        builder.addUInt8(slot: 0, value: ImageType.rawImage.rawValue, defaultValue: 0)
        builder.addOffset(slot: 1, targetOffset: rawImageOffset)
        builder.addInt32(slot: 2, value: duration, defaultValue: -1)
        let imageOffset = builder.endTable()

        return finishRequest(commandType: .image, commandOffset: imageOffset, builder: builder)
    }

    /// 构造 `Clear` 命令帧。
    public static func encodeClear(priority: Int32, builder: FlatBufferBuilder = FlatBufferBuilder(initialSize: 64)) -> Data {
        builder.clear()
        builder.startTable(numFields: 1)
        builder.addInt32(slot: 0, value: priority, defaultValue: 0)
        let clearOffset = builder.endTable()

        return finishRequest(commandType: .clear, commandOffset: clearOffset, builder: builder)
    }

    /// 构造 `Color` 命令帧（0x00RRGGBB）。
    public static func encodeColor(rgb: Int32, duration: Int32 = -1, builder: FlatBufferBuilder = FlatBufferBuilder(initialSize: 64)) -> Data {
        builder.clear()
        builder.startTable(numFields: 2)
        builder.addInt32(slot: 0, value: rgb, defaultValue: -1)
        builder.addInt32(slot: 1, value: duration, defaultValue: -1)
        let colorOffset = builder.endTable()

        return finishRequest(commandType: .color, commandOffset: colorOffset, builder: builder)
    }

    private static func finishRequest(commandType: CommandType, commandOffset: Int, builder: FlatBufferBuilder) -> Data {
        builder.startTable(numFields: 2)
        builder.addUInt8(slot: 0, value: commandType.rawValue, defaultValue: 0)
        builder.addOffset(slot: 1, targetOffset: commandOffset)
        let requestOffset = builder.endTable()
        builder.finish(rootOffset: requestOffset)
        return builder.framedData()
    }

    /// 解码 `hyperion_reply.fbs` 的 `Reply` 负载（不含 4 字节 TCP 长度头）。
    public static func decodeReply(payload: Data) -> Reply? {
        guard payload.count >= 8 else { return nil }
        return payload.withUnsafeBytes { raw in
            func readU16(_ offset: Int) -> UInt16? {
                guard offset >= 0, offset + 2 <= raw.count else { return nil }
                return UInt16(raw[offset]) | (UInt16(raw[offset + 1]) << 8)
            }
            func readU32(_ offset: Int) -> UInt32? {
                guard offset >= 0, offset + 4 <= raw.count else { return nil }
                return UInt32(raw[offset])
                    | (UInt32(raw[offset + 1]) << 8)
                    | (UInt32(raw[offset + 2]) << 16)
                    | (UInt32(raw[offset + 3]) << 24)
            }
            func readI32(_ offset: Int) -> Int32? {
                readU32(offset).map { Int32(bitPattern: $0) }
            }

            guard let rootOffsetU32 = readU32(0) else { return nil }
            let tablePos = Int(rootOffsetU32)
            guard let soffset = readI32(tablePos) else { return nil }
            let vtablePos = tablePos - Int(soffset)
            guard let vtableSize = readU16(vtablePos), vtableSize >= 4 else { return nil }

            func fieldPos(slot: Int) -> Int? {
                let entryOffset = vtablePos + 4 + slot * 2
                guard entryOffset + 2 <= vtablePos + Int(vtableSize),
                      let rel = readU16(entryOffset), rel > 0 else {
                    return nil
                }
                return tablePos + Int(rel)
            }

            var errorString: String?
            if let errField = fieldPos(slot: 0), let strRel = readU32(errField) {
                let strPos = errField + Int(strRel)
                if let strLen = readU32(strPos) {
                    let start = strPos + 4
                    let end = start + Int(strLen)
                    if end <= raw.count {
                        let slice = Data(raw[start..<end])
                        errorString = String(data: slice, encoding: .utf8)
                    }
                }
            }

            let video: Int32 = fieldPos(slot: 1).flatMap(readI32) ?? -1
            let registered: Int32 = fieldPos(slot: 2).flatMap(readI32) ?? -1
            return Reply(error: errorString, video: video, registered: registered)
        }
    }
}
