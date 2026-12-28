import ReplayKit
import Vision
import CoreImage
import UIKit

/// 广播上传扩展：读屏 → 降分辨率 → Vision OCR 英文 → 写入 App Group。
/// 扩展内存上限约 50MB：节流到 2fps、帧宽压到 720px、每帧 autoreleasepool。
final class SampleHandler: RPBroadcastSampleHandler {
    private var lastProcessTime: TimeInterval = 0
    private let minInterval: TimeInterval = 0.5   // 2 fps
    private let maxFrameWidth: CGFloat = 720
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var lastTexts: [String] = []

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {}

    override func broadcastFinished() {}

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
            guard let cgImage = ciContext.createCGImage(image, from: image.extent) else { return }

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

            let texts = items.map(\.text)
            let uiImage = UIImage(cgImage: cgImage)
            guard let jpeg = uiImage.jpegData(compressionQuality: 0.5) else { return }
            // 文字没变也更新帧（画面在动），但避免无意义的重复 OCR 结果抖动
            lastTexts = texts
            SharedStore.write(frameJPEG: jpeg,
                              snapshot: OCRSnapshot(timestamp: now, items: items))
        }
    }
}
