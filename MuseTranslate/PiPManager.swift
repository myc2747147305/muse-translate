import AVKit
import UIKit
import CoreMedia
import CoreVideo
import CoreImage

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
    /// 渲染诊断：最后一帧送入画面层的结果，界面直接显示方便真机定位黑屏。
    @Published private(set) var frameDiagnosticText: String = "画面层还没收到帧。"
    /// 当前占用悬浮窗的功能。翻译和指引共用一个悬浮窗，同一时间
    /// 只能一个往里塞帧；另一个的帧直接丢弃，避免两边打架黑屏。
    enum Source: String {
        case translate = "屏幕翻译"
        case guide = "屏幕指引"
    }
    @Published private(set) var activeSource: Source?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var enqueuedFrameCount = 0

    let displayLayer = AVSampleBufferDisplayLayer()
    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var hasRealFrame = false
    /// 一键恢复进行中：旧 PiP 还在异步停止时不能立刻重建 controller
    /// 并 start，否则新旧窗口动画叠在一起、同一 displayLayer 被两个
    /// controller 抢，悬浮窗就会抖。等 DidStop 回调再重建+重启。
    private var isResetting = false
    private var pendingStartSource: Source?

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
            // 纯手动：禁止系统在切 App 时自动把内嵌预览转成悬浮窗，
            // 只能由用户点「打开悬浮窗」启动（真机反馈自动弹出很烦）。
            pipController.canStartPictureInPictureAutomaticallyFromInline = false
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

    /// 占用悬浮窗：切换功能时清空画面层旧帧并立刻喂占位图，
    /// 不让上一功能的最后一帧（或黑屏）留在窗里。
    func claim(_ source: Source) {
        prepare()
        guard activeSource != source else { return }
        activeSource = source
        displayLayer.flush()
        hasRealFrame = false
        enqueuePlaceholder(for: source)
        statusText = "悬浮窗已切换到「\(source.rawValue)」，等待画面…"
    }

    func release(_ source: Source) {
        if activeSource == source { activeSource = nil }
    }

    func start(for source: Source) {
        claim(source)
        start()
    }

    func start() {
        // 恢复中（旧窗还没停完）：先记下要重启谁，DidStop 后统一重建再开，
        // 不在旧窗停止动画期间对新 controller 调 startPictureInPicture。
        if isResetting {
            pendingStartSource = activeSource ?? pendingStartSource
            statusText = "悬浮窗已重置，正在恢复…"
            return
        }
        prepare()
        guard let controller else {
            statusText = "悬浮窗打不开：系统不支持画中画。"
            return
        }
        if controller.isPictureInPictureActive {
            statusText = "悬浮窗已经打开，切到别的 App 就能看到。"
            return
        }
        if controller.isPictureInPicturePossible {
            statusText = "正在打开悬浮窗…"
            controller.startPictureInPicture()
        } else {
            // 不自动重试弹出：没准备好就如实提示，等用户再点一次。
            statusText = "悬浮窗暂时打不开：系统还没准备好。先确认预览里有画面，再点一次「打开悬浮窗」。"
        }
    }

    /// 一键恢复：悬浮窗卡住/黑屏/打不开时，拆掉 PiP controller
    /// 和画面层状态重建，不用杀 App。重建后重新占用当前功能、
    /// 喂占位图，等新帧进来自动恢复画面。
    func reset() {
        guard !isResetting else { return }
        // 旧窗还在显示：stop 是异步的，必须等 DidStop 再拆重建。
        // 以前同步拆掉并立刻 start，新旧窗口动画+同一画面层被抢，
        // 表现为点完一键恢复悬浮窗抖动。
        if let controller, controller.isPictureInPictureActive {
            isResetting = true
            pendingStartSource = activeSource
            statusText = "悬浮窗已重置，正在恢复…"
            controller.stopPictureInPicture()
            return
        }
        // 没在显示就不用等回调；也不在这里 start，调用方紧接着会 start，
        // 避免对新 controller 连调两次 startPictureInPicture。
        finishReset(restart: false)
    }

    /// 真正拆掉旧 controller 并重建；异步停止完成时顺势重新打开。
    private func finishReset(restart: Bool) {
        let source = pendingStartSource ?? activeSource
        isResetting = false
        pendingStartSource = nil
        possibleObservation?.invalidate()
        possibleObservation = nil
        controller = nil
        isActive = false
        isPossible = false
        displayLayer.flush()
        hasRealFrame = false
        activeSource = nil
        statusText = "悬浮窗已重置，正在恢复…"
        prepare()
        if let source {
            claim(source)
            if restart {
                start()
                // 新 controller 的 isPossible 可能晚一拍才变 true，
                // 只补一次延迟重试（不是轮询），免得恢复完还要手动再点。
                if !isActive {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        guard let self, !self.isResetting, !self.isActive,
                              self.activeSource == source else { return }
                        self.start()
                    }
                }
            }
        }
    }

    func stop() {
        controller?.stopPictureInPicture()
        if !isActive {
            statusText = "悬浮窗已关闭。"
        }
    }

    /// 把一帧合成图送进 PiP。带来源校验：当前占用者不是自己时丢弃，
    /// 切 tab 后翻译页的定时器还在跑也不会抢指引的悬浮窗（反之亦然）。
    func enqueue(image: UIImage, from source: Source) {
        // 恢复中旧窗还没停完，帧先丢弃，避免和占位图/新窗帧尺寸来回跳。
        guard !isResetting else { return }
        if activeSource == nil { claim(source) }
        guard activeSource == source else { return }
        hasRealFrame = true
        enqueueFrame(image: image)
    }

    /// 显示等待占位图（广播没开始/画面停了时用，避免黑屏）。
    func showPlaceholder(for source: Source) {
        if activeSource == nil { claim(source) }
        guard activeSource == source else { return }
        hasRealFrame = false
        enqueuePlaceholder(for: source)
    }

    private func enqueuePlaceholder(for source: Source? = nil) {
        enqueueFrame(image: Self.placeholderImage(source: source))
    }

    private func enqueueFrame(image: UIImage) {
        guard let cgImage = image.cgImage else {
            frameDiagnosticText = "画面层失败：合成图没有底层像素（cgImage 为空）。"
            return
        }
        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        // 关键修复（build 10）：合成图以前按屏幕 3 倍缩放生成，
        // 720 宽的帧变成 2160×4600 多、单帧 40MB，像素缓冲创建/
        // 入队容易失败且失败被静默吞掉，表现为预览和悬浮窗全黑。
        // 现在渲染端已固定 1 倍，这里再兜底把宽度压到 720 以内。
        var ciImage = CIImage(cgImage: cgImage)
        let srcW = CGFloat(cgImage.width), srcH = CGFloat(cgImage.height)
        if srcW > 720 {
            let s = 720 / srcW
            ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
        let width = Int(ciImage.extent.width.rounded())
        let height = Int(ciImage.extent.height.rounded())
        guard width > 0, height > 0 else {
            frameDiagnosticText = "画面层失败：帧尺寸为零（原图 \(cgImage.width)×\(cgImage.height)）。"
            return
        }
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let createStatus = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                  kCVPixelFormatType_32BGRA, attrs as CFDictionary,
                                  &pixelBuffer)
        guard createStatus == kCVReturnSuccess, let buffer = pixelBuffer else {
            frameDiagnosticText = "画面层失败：像素缓冲创建失败（\(width)×\(height)，错误码 \(createStatus)）。"
            return
        }
        // 用 CoreImage 把图渲染进像素缓冲并明确 sRGB，
        // 替代手写 CGContext 绘制（色彩空间/字节序出问题时会整帧发黑且无报错）。
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        ciContext.render(ciImage, to: buffer, bounds: ciImage.extent, colorSpace: srgb)

        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                     imageBuffer: buffer,
                                                     formatDescriptionOut: &formatDescription)
        guard let formatDescription else {
            frameDiagnosticText = "画面层失败：帧格式描述创建失败（\(width)×\(height)）。"
            return
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: displayLayer.controlTimebase.map { CMTimebaseGetTime($0) }
                ?? CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer,
            formatDescription: formatDescription, sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer)
        guard let sampleBuffer else {
            frameDiagnosticText = "画面层失败：样本缓冲创建失败（\(width)×\(height)）。"
            return
        }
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
        enqueuedFrameCount += 1
        let layerState: String
        switch displayLayer.status {
        case .unknown: layerState = "等待中"
        case .rendering: layerState = "正在显示"
        case .failed: layerState = "失败：\(displayLayer.error?.localizedDescription ?? "未知")"
        @unknown default: layerState = "未知状态"
        }
        frameDiagnosticText = "画面层已送入第 \(enqueuedFrameCount) 帧 · \(width)×\(height) · 状态：\(layerState)"
    }

    /// 中文占位图：广播还没开始 / 还没收到画面时，悬浮窗里显示这个而不是黑屏。
    private static func placeholderImage(source: Source? = nil) -> UIImage {
        // 占位图比例必须和该功能的真实帧一致（翻译面板 720×960、
        // 指引 720×1280），否则恢复时占位图→真实帧宽高比跳变，
        // 系统会动画缩放 PiP 窗口，看起来就是抖一下。
        let size = source == .guide
            ? CGSize(width: 720, height: 1280)
            : CGSize(width: 720, height: 960)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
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

            let bodyText: String
            switch source {
            case .guide:
                bodyText = "屏幕指引等待画面…\n先开始广播，或用自测模式"
            case .translate, .none:
                bodyText = "正在等待屏幕画面…\n先点广播按钮开始读屏"
            }
            let body = bodyText as NSString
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
        guard pictureInPictureController === controller else { return }
        statusText = "正在打开悬浮窗…"
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        guard pictureInPictureController === controller else { return }
        isActive = true
        statusText = "悬浮窗已打开，切到别的 App 就能看到。把小窗滑到屏幕边缘可以藏起来，拉回来继续看。"
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        guard pictureInPictureController === controller else { return }
        isActive = false
        statusText = "悬浮窗打开失败：\(error.localizedDescription)。先确认预览里有画面，再点一次。"
    }

    func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {}

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        // 一键恢复：旧窗停稳了才重建+重启，这是止抖的关键一步。
        if isResetting, pictureInPictureController === controller {
            finishReset(restart: true)
            return
        }
        // 旧 controller 的迟到回调不能覆盖新窗状态。
        guard pictureInPictureController === controller else { return }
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
        // 固定 1 倍缩放：默认按屏幕 3 倍生成会让帧变成 2160 宽、单帧约 40MB，
        // 像素缓冲入队失败被吞掉后预览/悬浮窗全黑（build 9 真机实测）。
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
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


/// 译文面板模式（build 11，默认）：悬浮窗只显示译文、纯色底，
/// 不回放整屏截图，从根本上消除「悬浮窗拍到自己」的无限套娃。
/// 代价是译文不再盖在英文原位置，靠中英对照对应。
/// 720×960（3:4）比手机长屏比例更宽，悬浮窗里字更大、
/// 系统捏合缩放的可用档位更实用。
/// build 13：按「段」显示——OCR 行先过滤碎片、长文本行合并成段
/// 整段翻译（见 TextBlocks），面板里中文段大字、英文段小字对照，
/// 不再是一行行碎片。段落字号略小但能整段读完。
enum PanelRenderer {
    static func render(blocks: [TextBlock], translations: [String: String]) -> UIImage {
        let size = CGSize(width: 720, height: 960)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            UIColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let title = "缪斯翻译" as NSString
            title.draw(at: CGPoint(x: 36, y: 30), withAttributes: [
                .font: UIFont.systemFont(ofSize: 44, weight: .bold),
                .foregroundColor: UIColor.white
            ])
            var y: CGFloat = 116
            if blocks.isEmpty {
                let hint = "正在识别屏幕文字…\n把英文页面停住几秒" as NSString
                hint.draw(in: CGRect(x: 36, y: y, width: size.width - 72, height: 220),
                          withAttributes: [
                            .font: UIFont.systemFont(ofSize: 40, weight: .medium),
                            .foregroundColor: UIColor(white: 0.85, alpha: 1)
                          ])
                return
            }
            for block in blocks.prefix(6) {
                if y > size.height - 110 { break }
                let zh = (translations[block.text]?.isEmpty == false
                          ? translations[block.text]! : "翻译中…") as NSString
                // 段落译文长，字号小一档换整段显示；短行保持大字。
                let zhFontSize: CGFloat = block.isParagraph ? 40 : 46
                let zhAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: zhFontSize, weight: .bold),
                    .foregroundColor: UIColor.white
                ]
                let zhMaxHeight: CGFloat = block.isParagraph ? 300 : 150
                let zhRect = zh.boundingRect(
                    with: CGSize(width: size.width - 72, height: zhMaxHeight),
                    options: [.usesLineFragmentOrigin], attributes: zhAttrs, context: nil)
                let zhHeight = min(zhRect.height, zhMaxHeight)
                zh.draw(in: CGRect(x: 36, y: y, width: size.width - 72,
                                   height: zhHeight),
                        withAttributes: zhAttrs)
                y += zhHeight + 6
                if y > size.height - 60 { break }
                let en = block.text as NSString
                let enAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 26),
                    .foregroundColor: UIColor(white: 0.62, alpha: 1)
                ]
                let enMaxHeight: CGFloat = block.isParagraph ? 110 : 80
                let enRect = en.boundingRect(
                    with: CGSize(width: size.width - 72, height: enMaxHeight),
                    options: [.usesLineFragmentOrigin], attributes: enAttrs, context: nil)
                let enHeight = min(enRect.height, enMaxHeight)
                en.draw(in: CGRect(x: 36, y: y, width: size.width - 72,
                                   height: enHeight),
                        withAttributes: enAttrs)
                y += enHeight + 34
            }
        }
    }
}
