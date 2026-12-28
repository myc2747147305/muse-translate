import Foundation

/// App 与广播扩展共享的数据（通过 App Group 容器文件传递）
public enum SharedConfig {
    public static let appGroupID = "group.com.muse.translate"
    public static let broadcastExtensionBundleID = "com.muse.translate.broadcast"

    public static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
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
