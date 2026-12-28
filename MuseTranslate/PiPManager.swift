import AVKit
import UIKit
import CoreMedia
import CoreVideo

/// 画中画悬浮窗：把「屏幕截图 + 中文译文盖在英文原位置」的画面
/// 以视频帧形式喂给 PiP 小窗。小窗浮在其他 App 之上、不挡点击，
/// 可拖动、可滑到屏幕边缘隐藏（系统 PiP 行为）。
final class PiPManager: NSObject, ObservableObject,
                        AVPictureInPictureSampleBufferPlaybackDelegate {
    @Published var isActive: Bool = false

    let displayLayer = AVSampleBufferDisplayLayer()
    private var controller: AVPictureInPictureController?
    private let ciContext = CIContext()

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    func prepare() {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              controller == nil else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
        controller = AVPictureInPictureController(contentSource: source)
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
    }

    func start() {
        prepare()
        controller?.startPictureInPicture()
        isActive = true
    }

    func stop() {
        controller?.stopPictureInPicture()
        isActive = false
    }

    /// 把一帧合成图送进 PiP
    func enqueue(image: UIImage) {
        guard let cgImage = image.cgImage else { return }
        let width = cgImage.width, height = cgImage.height
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                  kCVPixelFormatType_32BGRA, attrs as CFDictionary,
                                  &pixelBuffer) == kCVReturnSuccess,
              let buffer = pixelBuffer else { return }

        CVPixelBufferLockBaseAddress(buffer, [])
        if let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue) {
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                     imageBuffer: buffer,
                                                     formatDescriptionOut: &formatDescription)
        guard let formatDescription else { return }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer,
            formatDescription: formatDescription, sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer)
        if let sampleBuffer {
            displayLayer.enqueue(sampleBuffer)
        }
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    setPlaying playing: Bool) {}

    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController) -> Bool { false }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion: @escaping () -> Void) { completion() }
}

/// 把译文盖到截图上：每块英文位置画半透明黑底 + 中文
enum OverlayRenderer {
    static func render(frame: UIImage, items: [OCRItem],
                       translations: [String: String]) -> UIImage {
        let size = frame.size
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            frame.draw(in: CGRect(origin: .zero, size: size))
            for item in items {
                guard let chinese = translations[item.text], !chinese.isEmpty else { continue }
                // Vision 坐标原点左下 → UIKit 原点左上
                let rect = CGRect(x: item.boxX * size.width,
                                  y: (1 - item.boxY - item.boxH) * size.height,
                                  width: item.boxW * size.width,
                                  height: item.boxH * size.height)
                let padded = rect.insetBy(dx: -4, dy: -2)
                ctx.cgContext.setFillColor(UIColor.black.withAlphaComponent(0.78).cgColor)
                let path = UIBezierPath(roundedRect: padded, cornerRadius: 4)
                path.fill()

                let fontSize = max(11, min(rect.height * 0.95, 34))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
                    .foregroundColor: UIColor.white
                ]
                let text = chinese as NSString
                let maxWidth = max(padded.width, 60)
                let textRect = CGRect(x: padded.minX + 3, y: padded.minY + 1,
                                      width: maxWidth - 6, height: padded.height + fontSize)
                text.draw(in: textRect, withAttributes: attrs)
            }
        }
    }
}
