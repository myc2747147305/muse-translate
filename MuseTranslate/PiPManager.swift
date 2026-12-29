import AVKit
import UIKit
import CoreMedia
import CoreVideo

/// 画中画悬浮窗：把「屏幕截图 + 中文译文盖在英文原位置」的画面
/// 以视频帧形式喂给 PiP 小窗。小窗浮在其他 App 之上、不挡点击，
/// 可拖动、可滑到屏幕边缘隐藏（系统 PiP 行为）。
///
/// 真机修复要点（1.1）：
/// - 单例保活：切 tab / 切 App 时 controller 不被释放，悬浮窗不会自己消失。
/// - 给 displayLayer 装 CMTimebase（host clock、rate 1），否则帧可能被
///   系统当作「还没到播放时间」而不显示，isPictureInPicturePossible 也可能一直为 false。
/// - prepare 时先喂一张中文占位图，保证点「打开悬浮窗」前 layer 里已有画面。
/// - 实现 AVPictureInPictureControllerDelegate，失败原因如实暴露到 statusText，
///   界面不再无条件声称「悬浮窗已打开」。
final class PiPManager: NSObject, ObservableObject,
                        AVPictureInPictureSampleBufferPlaybackDelegate,
                        AVPictureInPictureControllerDelegate {
    /// 全 App 共用一个实例，避免 SwiftUI 视图重建时把 PiP controller 释放掉。
    static let shared = PiPManager()

    @Published private(set) var isActive: Bool = false
    @Published private(set) var isPossible: Bool = false
    /// 给界面显示的真实状态（中文）。
    @Published private(set) var statusText: String = "悬浮窗还没打开。"

    let displayLayer = AVSampleBufferDisplayLayer()
    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var hasRealFrame = false
    private var startRetryWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        installTimebase()
    }

    /// displayLayer 需要一条走动的时间轴，帧的 PTS（host clock）才能被正常呈现。
    private func installTimebase() {
        var timebase: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase)
        guard status == noErr, let timebase else { return }
        CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
        CMTimebaseSetRate(timebase, rate: 1.0)
        displayLayer.controlTimebase = timebase
    }

    func prepare() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            statusText = "这台设备不支持悬浮窗（画中画）。"
            return
        }
        if controller == nil {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
            let pipController = AVPictureInPictureController(contentSource: source)
            pipController.delegate = self
            // 切到别的 App 时允许系统自动把内嵌预览转成悬浮窗。
            pipController.canStartPictureInPictureAutomaticallyFromInline = true
            controller = pipController
            isPossible = pipController.isPictureInPicturePossible
            possibleObservation = pipController.observe(
                \.isPictureInPicturePossible, options: [.initial, .new]
            ) { [weak self] controller, _ in
                DispatchQueue.main.async {
                    self?.isPossible = controller.isPictureInPicturePossible
                }
            }
        }
        // 还没收到真实画面时，先喂占位图，让 PiP 有东西可显示、更容易进入 possible 状态。
        if !hasRealFrame {
            enqueuePlaceholder()
        }
    }

    func start() {
        prepare()
        guard let controller else {
            statusText = "悬浮窗打不开：系统不支持画中画。"
            return
        }
        if controller.isPictureInPictureActive {
            statusText = "悬浮窗已经打开，切到别的 App 就能看到。"
            return
        }
        statusText = "正在打开悬浮窗…"
        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
            return
        }
        // 刚喂完占位图时 possible 可能还没翻 true，给系统一点时间再试一次；
        // 仍不行就把真实状态说清楚，而不是假装已打开。
        startRetryWorkItem?.cancel()
        let retry = DispatchWorkItem { [weak self] in
            guard let self, let controller = self.controller else { return }
            if controller.isPictureInPictureActive {
                self.statusText = "悬浮窗已经打开，切到别的 App 就能看到。"
            } else if controller.isPictureInPicturePossible {
                controller.startPictureInPicture()
            } else {
                self.statusText = "悬浮窗暂时打不开：系统还没准备好。先确认预览里有画面，再点一次「打开悬浮窗」。"
            }
        }
        startRetryWorkItem = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: retry)
    }

    func stop() {
        startRetryWorkItem?.cancel()
        controller?.stopPictureInPicture()
        if !isActive {
            statusText = "悬浮窗已关闭。"
        }
    }

    /// 把一帧合成图送进 PiP（真实屏幕画面）。
    func enqueue(image: UIImage) {
        hasRealFrame = true
        enqueueFrame(image: image)
    }

    private func enqueuePlaceholder() {
        enqueueFrame(image: Self.placeholderImage())
    }

    private func enqueueFrame(image: UIImage) {
        guard let cgImage = image.cgImage else { return }
        if displayLayer.status == .failed {
            displayLayer.flush()
        }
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
        guard let sampleBuffer else { return }
        // 直播帧：让系统立即显示，不要按时间戳排队等待。
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let rawDict = CFArrayGetValueAtIndex(attachments, 0) {
            let dict = unsafeBitCast(rawDict, to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        displayLayer.enqueue(sampleBuffer)
    }

    /// 中文占位图：广播还没开始 / 还没收到画面时，悬浮窗里显示这个而不是黑屏。
    private static func placeholderImage() -> UIImage {
        let size = CGSize(width: 720, height: 1280)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            UIColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            let title = "缪斯翻译" as NSString
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 72, weight: .bold),
                .foregroundColor: UIColor.white
            ]
            let titleSize = title.size(withAttributes: titleAttrs)
            title.draw(at: CGPoint(x: (size.width - titleSize.width) / 2, y: 420),
                       withAttributes: titleAttrs)

            let body = "正在等待屏幕画面…\n先点广播按钮开始读屏" as NSString
            let bodyStyle = NSMutableParagraphStyle()
            bodyStyle.alignment = .center
            bodyStyle.lineSpacing = 16
            let bodyAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 44, weight: .medium),
                .foregroundColor: UIColor(white: 0.85, alpha: 1),
                .paragraphStyle: bodyStyle
            ]
            body.draw(in: CGRect(x: 60, y: 560, width: size.width - 120, height: 260),
                      withAttributes: bodyAttrs)
        }
    }

    // MARK: AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        statusText = "正在打开悬浮窗…"
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        isActive = true
        statusText = "悬浮窗已打开，切到别的 App 就能看到。把小窗滑到屏幕边缘可以藏起来，拉回来继续看。"
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        isActive = false
        statusText = "悬浮窗打开失败：\(error.localizedDescription)。先确认预览里有画面，再点一次。"
    }

    func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {}

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        isActive = false
        statusText = "悬浮窗已关闭。"
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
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
