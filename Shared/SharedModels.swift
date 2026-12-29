import Foundation

/// App 与广播扩展共享的数据（通过 App Group 容器文件传递）
///
/// 重要：iloader / AltStore / SideStore 这类免费 Apple ID 签名工具会把
/// App Group 改写成带 Team ID 后缀的实际标识，并把实际值写进主 App 与
/// 扩展各自 Info.plist 的 `ALTAppGroups`。如果代码硬编码原始 group，
/// 主 App 与广播扩展会各自读不到对方的容器（表现为预览全黑、无画面）。
/// 因此这里在运行时解析：优先 ALTAppGroups，再试原始 group，
/// 选第一个能拿到容器 URL 的候选。主 App 与扩展共用同一份解析逻辑。
public enum SharedConfig {
    /// 工程里声明的原始 App Group（付费签名 / Xcode 直装时用这个）。
    public static let declaredAppGroupID = "group.com.muse.translate"

    /// 兼容旧代码的别名（注意：这只是声明值，不一定是实际生效值）。
    public static var appGroupID: String { declaredAppGroupID }

    /// 广播扩展的 bundle ID。免费签名同样可能改写 bundle ID（追加 Team ID），
    /// 所以从当前进程的 bundle ID 推导：主 App 是 `X` 时扩展是 `X.broadcast`；
    /// 在扩展进程里当前 ID 本身已以 `.broadcast` 结尾，直接用它。
    public static var broadcastExtensionBundleID: String {
        guard let current = Bundle.main.bundleIdentifier, !current.isEmpty else {
            return "com.muse.translate.broadcast"
        }
        if current.hasSuffix(".broadcast") { return current }
        return current + ".broadcast"
    }

    /// 签名工具写入 Info.plist 的实际 App Group 列表（兼容数组与字符串两种写法）。
    private static var signedAppGroupIDs: [String] {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") else {
            return []
        }
        if let list = raw as? [String] {
            return list.filter { !$0.isEmpty }
        }
        if let single = raw as? String, !single.isEmpty {
            return [single]
        }
        if let list = raw as? [Any] {
            return list.compactMap { $0 as? String }.filter { !$0.isEmpty }
        }
        return []
    }

    /// 候选顺序：签名后的实际 group 在前，原始声明 group 在后，去重。
    private static var candidateAppGroupIDs: [String] {
        var seen = Set<String>()
        return (signedAppGroupIDs + [declaredAppGroupID]).filter { seen.insert($0).inserted }
    }

    /// 实际生效的共享容器。逐个候选尝试，返回第一个系统认可的容器。
    public static var containerURL: URL? {
        for groupID in candidateAppGroupIDs {
            if let url = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: groupID) {
                return url
            }
        }
        return nil
    }

    /// 诊断用：共享通道是否可用。只暴露布尔值，不暴露实际 group 标识（含 Team ID）。
    public static var isSharedContainerAvailable: Bool { containerURL != nil }

    /// 诊断文案（可直接显示在界面上，不含 Team ID）。
    public static var sharedChannelStatusText: String {
        isSharedContainerAvailable ? "共享通道正常" : "共享通道异常"
    }

    public static var frameURL: URL? { containerURL?.appendingPathComponent("latest-frame.jpg") }
    public static var ocrURL: URL? { containerURL?.appendingPathComponent("latest-ocr.json") }
}

/// 一块识别出的英文文字。box 为 Vision 归一化坐标（原点在左下角，0~1）
public struct OCRItem: Codable, Identifiable {
    public var id: String { "\(boxX)-\(boxY)-\(text)" }
    public var text: String
    public var boxX: Double
    public var boxY: Double
    public var boxW: Double
    public var boxH: Double
    public init(text: String, boxX: Double, boxY: Double, boxW: Double, boxH: Double) {
        self.text = text; self.boxX = boxX; self.boxY = boxY; self.boxW = boxW; self.boxH = boxH
    }
}

public struct OCRSnapshot: Codable {
    public var timestamp: TimeInterval
    public var items: [OCRItem]
    public init(timestamp: TimeInterval, items: [OCRItem]) {
        self.timestamp = timestamp; self.items = items
    }
}

public enum SharedStore {
    public static func write(frameJPEG: Data, snapshot: OCRSnapshot) {
        guard let frameURL = SharedConfig.frameURL, let ocrURL = SharedConfig.ocrURL else { return }
        try? frameJPEG.write(to: frameURL, options: .atomic)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: ocrURL, options: .atomic)
        }
    }

    public static func readSnapshot() -> OCRSnapshot? {
        guard let url = SharedConfig.ocrURL,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(OCRSnapshot.self, from: data)
    }

    public static func readFrameData() -> Data? {
        guard let url = SharedConfig.frameURL else { return nil }
        return try? Data(contentsOf: url)
    }
}

/// 本机回环帧传输协议（主 App 监听、广播扩展发送），两端共用。
/// 包格式：[4B 大端总长][1B 类型][4B 大端 JSON 长][JSON][JPEG]
public enum FrameTransport {
    public static let port: UInt16 = 18765

    public enum Kind: UInt8 {
        case ping = 0
        case frame = 1
    }

    public struct Decoded {
        public var kind: Kind
        public var snapshot: OCRSnapshot?
        public var jpeg: Data?
    }

    public static func pingPacket() -> Data {
        encode(kind: .ping, snapshot: nil, jpeg: nil)
    }

    public static func framePacket(snapshot: OCRSnapshot, jpeg: Data) -> Data? {
        guard let json = try? JSONEncoder().encode(snapshot) else { return nil }
        return encode(kind: .frame, json: json, jpeg: jpeg)
    }

    private static func encode(kind: Kind, snapshot: OCRSnapshot?, jpeg: Data?) -> Data {
        let json = snapshot.flatMap { try? JSONEncoder().encode($0) } ?? Data()
        return encode(kind: kind, json: json, jpeg: jpeg)
    }

    private static func encode(kind: Kind, json: Data, jpeg: Data?) -> Data {
        var payload = Data()
        payload.append(kind.rawValue)
        appendUInt32BE(UInt32(json.count), to: &payload)
        payload.append(json)
        if let jpeg { payload.append(jpeg) }
        var packet = Data()
        appendUInt32BE(UInt32(payload.count), to: &packet)
        packet.append(payload)
        return packet
    }

    /// packet 不含最外层 4B 总长。
    public static func decode(_ packet: Data) -> Decoded? {
        guard packet.count >= 5, let kind = Kind(rawValue: packet[packet.startIndex]) else {
            return nil
        }
        let jsonLength = Int(readUInt32BE(packet, at: 1))
        guard jsonLength >= 0, packet.count >= 5 + jsonLength else { return nil }
        let jsonStart = packet.startIndex + 5
        let json = packet.subdata(in: jsonStart..<(jsonStart + jsonLength))
        let jpeg = packet.count > 5 + jsonLength
            ? packet.subdata(in: (jsonStart + jsonLength)..<packet.endIndex)
            : nil
        let snapshot = json.isEmpty ? nil : try? JSONDecoder().decode(OCRSnapshot.self, from: json)
        return Decoded(kind: kind, snapshot: snapshot, jpeg: jpeg)
    }

    public static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        guard data.count >= offset + 4 else { return 0 }
        return (UInt32(data[base]) << 24) | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8) | UInt32(data[base + 3])
    }

    private static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
