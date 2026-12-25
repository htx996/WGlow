import Foundation
import Network

public enum ConnectionStatus: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(detail: String)
    case failed(String)

    public var label: String {
        switch self {
        case .disconnected: return "未连接"
        case .connecting: return "连接中…"
        case .connected(let detail): return detail.isEmpty ? "已连接" : "已连接（\(detail)）"
        case .failed(let msg): return "连接失败：\(msg)"
        }
    }

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// Hyperion.ng FlatBuffers TCP 客户端（默认端口 19400）。
/// 特性：
/// - 持久化 TCP 连接 + 自动 Register + 指数退避重连
/// - 发送背压保护：如果上一帧尚未发完，直接丢弃旧帧，确保灯效始终低延迟
/// - 解析服务器返回的 4 字节大端长度头 + FlatBuffer `Reply`
public final class HyperionFlatBufferClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.hyperionswift.flatbuf", qos: .userInteractive)
    private let builder = FlatBufferBuilder(initialSize: 128 * 1024)

    private var connection: NWConnection?
    private var config: HyperionServerConfig?
    private var isRunning = false
    private var isSendInFlight = false
    private var pendingFrame: Data?
    private var receiveBuffer = Data()
    private var reconnectDelay: TimeInterval = 1.0
    private var reconnectWorkItem: DispatchWorkItem?
    private var registeredPriority: Int32?

    public var onStatusChanged: ((ConnectionStatus) -> Void)?
    public var onFrameSent: (() -> Void)?
    public var onFrameDropped: (() -> Void)?

    public init() {}

    public func start(config: HyperionServerConfig) {
        queue.async { [weak self] in
            guard let self else { return }
            self.config = config
            self.isRunning = true
            self.reconnectDelay = 1.0
            self.connectInternal()
        }
    }

    public func stop(clearPriority: Bool = true) {
        queue.async { [weak self] in
            guard let self else { return }
            self.isRunning = false
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.pendingFrame = nil

            if clearPriority, let conn = self.connection, let cfg = self.config, conn.state == .ready {
                let clearPacket = HyperionFlatBufferCodec.encodeClear(priority: cfg.priority, builder: self.builder)
                conn.send(content: clearPacket, completion: .contentProcessed { [weak conn] _ in
                    conn?.cancel()
                })
            } else {
                self.connection?.cancel()
            }
            self.connection = nil
            self.isSendInFlight = false
            self.registeredPriority = nil
            self.receiveBuffer.removeAll(keepingCapacity: false)
            self.onStatusChanged?(.disconnected)
        }
    }

    public func sendRawImage(rgbData: Data, width: Int, height: Int) {
        queue.async { [weak self] in
            guard let self, self.isRunning, let conn = self.connection, conn.state == .ready else {
                return
            }
            let packet = HyperionFlatBufferCodec.encodeRawImage(
                rgbData: rgbData,
                width: Int32(width),
                height: Int32(height),
                duration: -1,
                builder: self.builder
            )
            if self.isSendInFlight {
                // 背压：保留最新帧，覆盖旧帧
                if self.pendingFrame != nil {
                    self.onFrameDropped?()
                }
                self.pendingFrame = packet
                return
            }
            self.sendPacket(packet, over: conn, countAsVideoFrame: true)
        }
    }

    public func sendClear() {
        queue.async { [weak self] in
            guard let self, let cfg = self.config, let conn = self.connection, conn.state == .ready else {
                return
            }
            self.pendingFrame = nil
            let packet = HyperionFlatBufferCodec.encodeClear(priority: cfg.priority, builder: self.builder)
            self.sendPacket(packet, over: conn, countAsVideoFrame: false)
        }
    }

    private func connectInternal() {
        guard isRunning, let cfg = config else { return }
        reconnectWorkItem?.cancel()
        connection?.cancel()
        isSendInFlight = false
        pendingFrame = nil
        receiveBuffer.removeAll(keepingCapacity: true)
        registeredPriority = nil

        guard let port = NWEndpoint.Port(rawValue: cfg.flatBufferPort) else {
            onStatusChanged?(.failed("端口无效"))
            return
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 5
        let params = NWParameters(tls: nil, tcp: tcpOptions)

        let conn = NWConnection(host: NWEndpoint.Host(cfg.host), port: port, using: params)
        self.connection = conn
        onStatusChanged?(.connecting)

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, conn === self.connection else { return }
            switch state {
            case .ready:
                self.reconnectDelay = 1.0
                self.register(on: conn, config: cfg)
                self.receiveLoop(on: conn)
                self.onStatusChanged?(.connected(detail: "\(cfg.host):\(cfg.flatBufferPort)"))
            case .failed(let error):
                self.handleDisconnect(reason: error.localizedDescription)
            case .cancelled:
                break
            case .waiting(let error):
                self.onStatusChanged?(.failed(error.localizedDescription))
            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    private func register(on conn: NWConnection, config: HyperionServerConfig) {
        let packet = HyperionFlatBufferCodec.encodeRegister(
            origin: config.origin,
            priority: config.priority,
            builder: builder
        )
        sendPacket(packet, over: conn, countAsVideoFrame: false)
    }

    private func sendPacket(_ packet: Data, over conn: NWConnection, countAsVideoFrame: Bool) {
        isSendInFlight = true
        conn.send(content: packet, completion: .contentProcessed { [weak self, weak conn] error in
            guard let self, let conn, conn === self.connection else { return }
            self.isSendInFlight = false
            if let error {
                self.handleDisconnect(reason: error.localizedDescription)
                return
            }
            if countAsVideoFrame {
                self.onFrameSent?()
            }
            if let next = self.pendingFrame {
                self.pendingFrame = nil
                self.sendPacket(next, over: conn, countAsVideoFrame: true)
            }
        })
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn, conn === self.connection else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.drainReplies()
            }
            if isComplete {
                self.handleDisconnect(reason: "服务端关闭连接")
                return
            }
            if let error {
                self.handleDisconnect(reason: error.localizedDescription)
                return
            }
            self.receiveLoop(on: conn)
        }
    }

    private func drainReplies() {
        while receiveBuffer.count >= 4 {
            let b0 = UInt32(receiveBuffer[receiveBuffer.startIndex])
            let b1 = UInt32(receiveBuffer[receiveBuffer.startIndex + 1])
            let b2 = UInt32(receiveBuffer[receiveBuffer.startIndex + 2])
            let b3 = UInt32(receiveBuffer[receiveBuffer.startIndex + 3])
            let len = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
            guard len > 0, len <= 65536 else {
                receiveBuffer.removeAll(keepingCapacity: true)
                return
            }
            guard receiveBuffer.count >= 4 + len else {
                return
            }
            let payload = receiveBuffer.subdata(in: (receiveBuffer.startIndex + 4)..<(receiveBuffer.startIndex + 4 + len))
            receiveBuffer.removeSubrange(receiveBuffer.startIndex..<(receiveBuffer.startIndex + 4 + len))
            if let reply = HyperionFlatBufferCodec.decodeReply(payload: payload) {
                if !reply.isSuccess, let err = reply.error {
                    onStatusChanged?(.failed(err))
                } else if reply.registered >= 0 {
                    registeredPriority = reply.registered
                    if let cfg = config {
                        onStatusChanged?(.connected(detail: "\(cfg.host):\(cfg.flatBufferPort) P\(reply.registered)"))
                    }
                }
            }
        }
    }

    private func handleDisconnect(reason: String) {
        connection?.cancel()
        connection = nil
        isSendInFlight = false
        pendingFrame = nil
        registeredPriority = nil
        onStatusChanged?(.failed(reason))

        guard isRunning else { return }
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 1.8, 15.0)
        let item = DispatchWorkItem { [weak self] in
            self?.connectInternal()
        }
        reconnectWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }
}
