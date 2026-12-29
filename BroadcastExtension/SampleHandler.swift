import ReplayKit
import Vision
import CoreImage
import UIKit
import Network

/// 广播上传扩展：读屏 → 降分辨率 → Vision OCR 英文 →
/// 通过本机回环 TCP（127.0.0.1:18765）发给主 App。
/// 1.2 起不再依赖 App Group（免费签名后真机不可用），
/// App Group 文件仅作可选回退顺手写一份（写不进去就算了）。
/// 扩展内存上限约 50MB：节流到 2fps、帧宽压到 720px、
/// 每帧 autoreleasepool、发送中就丢弃新帧不堆积。
final class SampleHandler: RPBroadcastSampleHandler {
    private var lastProcessTime: TimeInterval = 0
    private let minInterval: TimeInterval = 0.5   // 2 fps
    private let maxFrameWidth: CGFloat = 720
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    // 回环客户端状态，全部在 netQueue 上访问。
    private let netQueue = DispatchQueue(label: "com.muse.translate.broadcast.net")
    private var connection: NWConnection?
    private var connectionReady = false
    private var sendInFlight = false
    private var sendStartTime: TimeInterval = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var broadcastActive = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        netQueue.async { [weak self] in
            self?.broadcastActive = true
            self?.connectIfNeeded()
        }
    }

    override func broadcastFinished() {
        netQueue.async { [weak self] in
            guard let self else { return }
            self.broadcastActive = false
            self.reconnectWorkItem?.cancel()
            self.connection?.cancel()
            self.connection = nil
            self.connectionReady = false
            self.sendInFlight = false
        }
    }

    // MARK: - 回环连接

    private func connectIfNeeded() {
        guard broadcastActive, connection == nil else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        let conn = NWConnection(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: FrameTransport.port)!,
            using: params)
        connection = conn
        connectionReady = false
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.connectionReady = true
            case .failed, .cancelled:
                if self.connection === conn {
                    self.connection = nil
                    self.connectionReady = false
                    self.sendInFlight = false
                }
                self.scheduleReconnect()
            default:
                break
            }
        }
        conn.start(queue: netQueue)
    }

    private func scheduleReconnect() {
        guard broadcastActive, reconnectWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.reconnectWorkItem = nil
            self?.connectIfNeeded()
        }
        reconnectWorkItem = work
        netQueue.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// 发送一帧。连接没就绪或上一帧还没发完就直接丢弃，
    /// 宁可少一帧也不在扩展里堆积内存。失败则断开等重连。
    private func sendFrame(snapshot: OCRSnapshot, jpeg: Data) {
        netQueue.async { [weak self] in
            guard let self else { return }
            // 发送卡死看门狗：上一帧超过 3 秒没回调就断开重连，
            // 不让一帧堵死整条通道（表现为画面冻住、重开才好）。
            if self.sendInFlight,
               Date().timeIntervalSince1970 - self.sendStartTime > 3 {
                self.connection?.cancel()
                self.connection = nil
                self.connectionReady = false
                self.sendInFlight = false
                self.scheduleReconnect()
                return
            }
            guard self.connectionReady, let conn = self.connection,
                  !self.sendInFlight,
                  let packet = FrameTransport.framePacket(snapshot: snapshot, jpeg: jpeg)
            else {
                self.connectIfNeeded()
                return
            }
            self.sendInFlight = true
            self.sendStartTime = Date().timeIntervalSince1970
            conn.send(content: packet, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.sendInFlight = false
                if error != nil {
                    conn.cancel()   // stateUpdateHandler 里安排重连
                }
            })
        }
    }

    // MARK: - 读屏处理

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        let now = Date().timeIntervalSince1970
        guard now - lastProcessTime >= minInterval else { return }
        lastProcessTime = now

        autoreleasepool {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            var image = CIImage(cvPixelBuffer: pixelBuffer)
            let scale = maxFrameWidth / image.extent.width
            if scale < 1 {
                image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
            guard let cgImage = ciContext.createCGImage(
                image, from: image.extent, format: .BGRA8,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return }

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["en-US"]
            request.usesLanguageCorrection = false

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try? handler.perform([request])

            let items: [OCRItem] = (request.results ?? []).compactMap { obs in
                guard let candidate = obs.topCandidates(1).first,
                      candidate.confidence > 0.4,
                      candidate.string.rangeOfCharacter(from: .letters) != nil else { return nil }
                let b = obs.boundingBox
                return OCRItem(text: candidate.string,
                               boxX: Double(b.origin.x), boxY: Double(b.origin.y),
                               boxW: Double(b.width), boxH: Double(b.height))
            }

            let uiImage = UIImage(cgImage: cgImage)
            guard let jpeg = uiImage.jpegData(compressionQuality: 0.45) else { return }
            let snapshot = OCRSnapshot(timestamp: now, items: items)
            // 主通道：本机回环。回退：App Group 文件（可用时才写得进去）。
            sendFrame(snapshot: snapshot, jpeg: jpeg)
            SharedStore.write(frameJPEG: jpeg, snapshot: snapshot)
        }
    }
}
