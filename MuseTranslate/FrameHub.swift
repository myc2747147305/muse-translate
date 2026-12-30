import Foundation
import Network

/// 本机回环帧通道（1.2 起的主传输，取代 App Group 依赖）。
///
/// 背景：iloader 免费签名后 App Group 容器在真机上不可用
/// （诊断「共享通道异常 · 还没收到画面」、PiP 全黑），运行时解析
/// ALTAppGroups 也没救回来。改走 loopback TCP：
/// 主 App 在 127.0.0.1:18765 起 NWListener，广播扩展作为客户端
/// 把降采样 JPEG 帧 + OCR 结果发过来。回环不经过任何外部网络，
/// 画面不出手机。App Group 文件只保留为可选回退。
///
/// 包格式：[4B 大端总长][1B 类型: 0=ping 1=帧][4B 大端 JSON 长][JSON][JPEG]
final class FrameHub: ObservableObject {
    static let shared = FrameHub()

    @Published private(set) var statusText = "本机通道未启动"
    @Published private(set) var lastFrameDate: Date?
    @Published private(set) var lastItemCount = 0
    /// 帧序号，界面轮询时靠它判断有没有新帧。
    @Published private(set) var frameSequence: UInt64 = 0

    private(set) var latestSnapshot: OCRSnapshot?
    private(set) var latestFrameData: Data?

    private let queue = DispatchQueue(label: "com.muse.translate.framehub")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var buffers: [ObjectIdentifier: Data] = [:]
    private var extensionConnected = false
    private var didPrimeLocalNetwork = false

    private init() {}

    /// 幂等：重复调用不会重复监听。App 启动和进入相关页面时都可调用。
    func start() {
        queue.async { [weak self] in
            guard let self, self.listener == nil else { return }
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcp)
            // 只绑回环地址，局域网里其他设备连不进来。
            params.requiredLocalEndpoint = .hostPort(
                host: NWEndpoint.Host("127.0.0.1"),
                port: NWEndpoint.Port(rawValue: FrameTransport.port)!)
            do {
                let listener = try NWListener(using: params)
                self.listener = listener
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let listener else { return }
                    self?.handleListenerState(state, from: listener)
                }
                listener.newConnectionHandler = { [weak self] connection in
                    self?.accept(connection)
                }
                listener.start(queue: self.queue)
            } catch {
                self.publishStatus("本机通道启动失败：\(error.localizedDescription)")
            }
        }
    }

    /// 一键恢复：拆掉监听和所有连接重新来。广播扩展发现连接断开
    /// 会在 1 秒后自动重连，画面随之恢复，不用重启广播或 App。
    func restart() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            for connection in self.connections.values { connection.cancel() }
            self.connections.removeAll()
            self.buffers.removeAll()
            self.extensionConnected = false
            self.didPrimeLocalNetwork = false
            DispatchQueue.main.async {
                self.statusText = "本机通道已重置，等待广播重新连接…"
            }
            self.start()
        }
    }

    private func handleListenerState(_ state: NWListener.State, from source: NWListener) {
        // 一键恢复重启后，旧监听的 cancelled/failed 回调可能迟到；
        // 不认身份就把新监听的引用清掉，看门狗随即再起一个抢同一端口，
        // 失败→2 秒重试循环，画面断断续续。只处理当前监听的回调。
        guard listener === source else { return }
        switch state {
        case .ready:
            publishStatus(extensionConnected
                ? "本机通道已连接，等待画面"
                : "本机通道已启动，等待广播连接")
            primeLocalNetworkPermission()
        case .failed(let error):
            listener?.cancel()
            listener = nil
            publishStatus("本机通道启动失败：\(error.localizedDescription)，正在自动重试…")
            // 自动恢复：2 秒后重新监听，不用用户杀 App 重开。
            queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.start()
            }
        case .cancelled:
            listener = nil
        default:
            break
        }
    }

    /// 前台自连一次：若系统把回环连接算作本地网络访问，
    /// 授权弹窗会在 App 前台时出现（扩展在后台发起时弹窗会被系统
    /// 直接拒绝且不提示）。ping 包不计入帧状态。
    private func primeLocalNetworkPermission() {
        guard !didPrimeLocalNetwork else { return }
        didPrimeLocalNetwork = true
        let connection = NWConnection(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: FrameTransport.port)!,
            using: .tcp)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(content: FrameTransport.pingPacket(),
                                completion: .contentProcessed { _ in
                                    connection.cancel()
                                })
            case .failed, .cancelled:
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        buffers[id] = Data()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receiveLoop(connection, id: id)
            case .failed, .cancelled:
                self.connections[id] = nil
                self.buffers[id] = nil
                if self.connections.isEmpty {
                    self.extensionConnected = false
                    if self.lastFrameDate == nil {
                        self.publishStatus("本机通道已启动，等待广播连接")
                    }
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveLoop(_ connection: NWConnection, id: ObjectIdentifier) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                var buffer = self.buffers[id] ?? Data()
                buffer.append(data)
                self.drainPackets(&buffer)
                self.buffers[id] = buffer
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.receiveLoop(connection, id: id)
        }
    }

    private func drainPackets(_ buffer: inout Data) {
        while buffer.count >= 4 {
            let length = FrameTransport.readUInt32BE(buffer, at: 0)
            // 单帧上限 2MB，超了说明数据错位，直接断开重连比硬解析安全。
            guard length > 0, length <= 2_000_000 else {
                buffer.removeAll()
                return
            }
            guard buffer.count >= 4 + Int(length) else { return }
            let packet = buffer.subdata(in: 4..<(4 + Int(length)))
            buffer.removeSubrange(0..<(4 + Int(length)))
            handlePacket(packet)
        }
    }

    private func handlePacket(_ packet: Data) {
        guard let decoded = FrameTransport.decode(packet) else { return }
        switch decoded.kind {
        case .ping:
            break
        case .frame:
            guard let snapshot = decoded.snapshot, let jpeg = decoded.jpeg else { return }
            extensionConnected = true
            let date = Date(timeIntervalSince1970: snapshot.timestamp)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.latestSnapshot = snapshot
                self.latestFrameData = jpeg
                self.lastFrameDate = date
                self.lastItemCount = snapshot.items.count
                self.frameSequence += 1
                let formatter = DateFormatter()
                formatter.dateFormat = "HH:mm:ss"
                self.statusText = "本机通道已收到画面 \(formatter.string(from: date)) · OCR \(snapshot.items.count) 条"
            }
        }
    }

    private func publishStatus(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            // 已收到画面后不让等待类状态把好消息盖掉。
            guard let self, self.lastFrameDate == nil || text.contains("失败") else { return }
            self.statusText = text
        }
    }
}
