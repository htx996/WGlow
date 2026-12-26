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

/// 持久化 TCP：只有服务端确认 Register 后才发送图像；同一时刻最多等待一条回复。
/// 采集线程邮箱始终只保留最新图像，静态桌面每秒保活，不积压完整图像。
public final class HyperionFlatBufferClient: @unchecked Sendable {
    private struct Frame {
        let rgb: Data
        let width: Int32
        let height: Int32
    }
    private enum Request: Equatable { case register, image, clear }

    private let queue = DispatchQueue(label: "com.hyperionswift.flatbuf", qos: .userInteractive)
    private let builder = FlatBufferBuilder(initialSize: 128 * 1024)
    private let mailboxLock = NSLock()
    private var acceptingFrames = false
    private var mailboxFrame: Frame?
    private var drainScheduled = false

    private var connection: NWConnection?
    private var config: HyperionServerConfig?
    private var isRunning = false
    private var registered = false
    private var awaiting: Request?
    private var clearRequested = false
    private var pendingFrame: Frame?
    private var manualFrame: Frame?
    private var latestScreen: Frame?
    private var lastPacket: Data?
    private var lastSendTime = -Double.infinity
    private var receiveBuffer = Data()
    private var reconnectDelay: TimeInterval = 1
    private var reconnectWorkItem: DispatchWorkItem?
    private var replyTimeout: DispatchWorkItem?
    private var keepaliveTimer: DispatchSourceTimer?

    public var onStatusChanged: ((ConnectionStatus) -> Void)?
    public var onFrameSent: (() -> Void)?
    public var onFrameDropped: (() -> Void)?

    public init() {}

    public func start(config: HyperionServerConfig) {
        queue.async { [self] in
            self.stopInternal(clearPriority: false)
            guard (100...199).contains(config.priority), config.flatBufferPort != 0 else {
                self.onStatusChanged?(.failed("Hyperion 优先级必须在 100...199，且端口有效"))
                return
            }
            self.config = config
            self.isRunning = true
            self.reconnectDelay = 1
            self.mailboxLock.withLock { self.acceptingFrames = true }
            self.connectInternal()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.pump() }
            self.keepaliveTimer = timer
            timer.resume()
        }
    }

    public func stop(clearPriority: Bool = true) {
        queue.async { self.stopInternal(clearPriority: clearPriority) }
    }

    public func stopAndWait(clearPriority: Bool = true) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.stopInternal(clearPriority: clearPriority)
                continuation.resume()
            }
        }
    }

    private func stopInternal(clearPriority: Bool) {
        isRunning = false
        mailboxLock.withLock {
            acceptingFrames = false
            mailboxFrame = nil
        }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        replyTimeout?.cancel()
        replyTimeout = nil
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        pendingFrame = nil
        latestScreen = nil
        manualFrame = nil
        lastPacket = nil
        clearRequested = false
        awaiting = nil
        let wasRegistered = registered
        registered = false
        receiveBuffer.removeAll()
        if let conn = connection {
            if clearPriority, wasRegistered, let cfg = config, conn.state == .ready {
                let clear = HyperionFlatBufferCodec.encodeClear(priority: cfg.priority, builder: builder)
                conn.send(content: clear, completion: .contentProcessed { _ in conn.cancel() })
                queue.asyncAfter(deadline: .now() + 1) { conn.cancel() }
            } else { conn.cancel() }
        }
        connection = nil
        onStatusChanged?(.disconnected)
    }

    public func sendRawImage(rgbData: Data, width: Int, height: Int) {
        guard (1...640).contains(width), (1...360).contains(height),
              rgbData.count == width * height * 3 else { return }
        let schedule = mailboxLock.withLock { () -> Bool in
            guard acceptingFrames else { return false }
            mailboxFrame = Frame(rgb: rgbData, width: Int32(width), height: Int32(height))
            guard !drainScheduled else { return false }
            drainScheduled = true
            return true
        }
        if schedule {
            queue.async { [weak self] in self?.drainMailbox() }
        }
    }

    private func drainMailbox() {
        let frame = mailboxLock.withLock { () -> Frame? in
            defer { mailboxFrame = nil; drainScheduled = false }
            return mailboxFrame
        }
        guard isRunning, let frame else { return }
        latestScreen = frame
        guard manualFrame == nil else { return }
        if pendingFrame != nil { onFrameDropped?() }
        pendingFrame = frame
        pump()
    }

    /// Use the same registered FlatBuffer input for a local color hold.
    /// Continue caching the screen, and restore the latest frame on release.
    func holdColor(_ color: [UInt8]?) {
        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            if let color, color.count == 3 {
                self.manualFrame = Frame(rgb: Data(color), width: 1, height: 1)
            } else {
                guard self.manualFrame != nil else { return }
                self.manualFrame = nil
            }
            self.lastPacket = nil
            self.pendingFrame = self.manualFrame ?? self.latestScreen
            if self.pendingFrame == nil { self.clearRequested = true }
            self.pump()
        }
    }

    /// Clear 会取消服务端注册。必须等待 Clear 回复并重新 Register 后才恢复发送。
    public func sendClear() {
        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.clearRequested = true
            self.pendingFrame = nil
            self.lastPacket = nil
            self.pump()
        }
    }

    private func connectInternal() {
        guard isRunning, let cfg = config, let port = NWEndpoint.Port(rawValue: cfg.flatBufferPort) else { return }
        reconnectWorkItem?.cancel()
        connection?.cancel()
        replyTimeout?.cancel()
        awaiting = nil
        registered = false
        receiveBuffer.removeAll(keepingCapacity: true)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        let conn = NWConnection(host: NWEndpoint.Host(cfg.host), port: port, using: NWParameters(tls: nil, tcp: tcp))
        connection = conn
        onStatusChanged?(.connecting)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, conn === self.connection else { return }
            switch state {
            case .ready:
                self.receiveLoop(on: conn)
                self.pump()
            case .failed(let error), .waiting(let error):
                self.handleDisconnect(reason: error.localizedDescription)
            default: break
            }
        }
        conn.start(queue: queue)
    }

    private func pump() {
        guard isRunning, awaiting == nil, let cfg = config, let conn = connection, conn.state == .ready else { return }
        if !registered {
            send(HyperionFlatBufferCodec.encodeRegister(origin: cfg.origin, priority: cfg.priority, builder: builder), request: .register, over: conn)
            return
        }
        if clearRequested {
            clearRequested = false
            registered = false
            send(HyperionFlatBufferCodec.encodeClear(priority: cfg.priority, builder: builder), request: .clear, over: conn)
            return
        }
        if let frame = pendingFrame {
            pendingFrame = nil
            lastPacket = HyperionFlatBufferCodec.encodeRawImage(rgbData: frame.rgb, width: frame.width, height: frame.height, duration: 3000, builder: builder)
            if let packet = lastPacket { send(packet, request: .image, over: conn) }
        } else if let packet = lastPacket, ProcessInfo.processInfo.systemUptime - lastSendTime >= 1 {
            send(packet, request: .image, over: conn)
        }
    }

    private func send(_ packet: Data, request: Request, over conn: NWConnection) {
        awaiting = request
        if request == .image { lastSendTime = ProcessInfo.processInfo.systemUptime }
        conn.send(content: packet, completion: .contentProcessed { [weak self, weak conn] error in
            guard let self, let conn, conn === self.connection, let error else { return }
            self.handleDisconnect(reason: error.localizedDescription)
        })
        let timeout = DispatchWorkItem { [weak self, weak conn] in
            guard let self, let conn, conn === self.connection, self.awaiting != nil else { return }
            self.handleDisconnect(reason: "Hyperion 回复超时")
        }
        replyTimeout = timeout
        queue.asyncAfter(deadline: .now() + 3, execute: timeout)
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn, conn === self.connection else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.drainReplies()
            }
            guard conn === self.connection else { return }
            if let error { self.handleDisconnect(reason: error.localizedDescription) }
            else if isComplete { self.handleDisconnect(reason: "服务端关闭连接") }
            else { self.receiveLoop(on: conn) }
        }
    }

    private func drainReplies() {
        while receiveBuffer.count >= 4 {
            let i = receiveBuffer.startIndex
            let length = (Int(receiveBuffer[i]) << 24) | (Int(receiveBuffer[i+1]) << 16) | (Int(receiveBuffer[i+2]) << 8) | Int(receiveBuffer[i+3])
            guard (1...65536).contains(length) else { handleDisconnect(reason: "无效回复长度"); return }
            guard receiveBuffer.count >= 4 + length else { return }
            let data = receiveBuffer.subdata(in: (i+4)..<(i+4+length))
            receiveBuffer.removeSubrange(i..<(i+4+length))
            guard let reply = HyperionFlatBufferCodec.decodeReply(payload: data), reply.isSuccess,
                  let cfg = config else { handleDisconnect(reason: "Hyperion 拒绝请求或回复无效"); return }
            replyTimeout?.cancel()
            replyTimeout = nil
            let request = awaiting
            awaiting = nil
            if request == .register && reply.registered != cfg.priority {
                handleDisconnect(reason: "Hyperion 未确认优先级注册")
                return
            }
            if request == .clear || reply.registered != cfg.priority {
                registered = false
            } else {
                registered = true
                if request == .register {
                    reconnectDelay = 1
                    lastSendTime = -Double.infinity
                    onStatusChanged?(.connected(detail: "\(cfg.host):\(cfg.flatBufferPort) P\(cfg.priority)"))
                }
                if request == .image { onFrameSent?() }
            }
            pump()
        }
    }

    private func handleDisconnect(reason: String) {
        connection?.cancel()
        connection = nil
        awaiting = nil
        registered = false
        replyTimeout?.cancel()
        replyTimeout = nil
        onStatusChanged?(.failed(reason))
        guard isRunning else { return }
        reconnectWorkItem?.cancel()
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 1.8, 15)
        let item = DispatchWorkItem { [weak self] in self?.connectInternal() }
        reconnectWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }
}
