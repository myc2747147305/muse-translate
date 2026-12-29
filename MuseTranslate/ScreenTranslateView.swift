import SwiftUI
import ReplayKit
import Translation
import AVFoundation

struct ScreenTranslateView: View {
    // 单例保活：切 tab / 切 App 时悬浮窗不被释放。
    @ObservedObject private var pip = PiPManager.shared
    @State private var translations: [String: String] = [:]
    @State private var pendingTexts: [String] = []
    @State private var config: TranslationSession.Configuration?
    @State private var lastTimestamp: TimeInterval = 0
    // 诊断信息：下一次真机测试一眼定位卡在哪一环。
    @State private var sharedChannelOK: Bool = SharedConfig.isSharedContainerAvailable
    @State private var lastFrameDate: Date?
    @State private var lastItemCount: Int = 0
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    private var diagnosticsText: String {
        let channel = sharedChannelOK ? "共享通道正常" : "共享通道异常"
        let frame: String
        if let lastFrameDate {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            frame = "最近画面 \(formatter.string(from: lastFrameDate))，识别到 \(lastItemCount) 块文字"
        } else {
            frame = "还没收到画面"
        }
        return "诊断：\(channel) · \(frame)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("屏幕实时翻译").font(.title.bold())
                Text("先点下面的广播按钮开始读屏，再开悬浮窗，然后切到别的 App，译文会浮在上面。")
                    .foregroundStyle(.secondary)
                Text(diagnosticsText)
                    .font(.footnote)
                    .foregroundStyle(sharedChannelOK ? Color.secondary : Color.red)
                Text(pip.statusText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Text("第一步：开始读屏").font(.title3.bold())
                BroadcastPickerView()
                    .frame(width: 72, height: 72)
                Text("点上面的按钮，选择「缪斯屏幕翻译」，点开始广播。系统会显示红色录制标记，这是苹果的规定。")
                    .foregroundStyle(.secondary)

                Text("第二步：打开悬浮窗").font(.title3.bold())
                // PiP 的画面层需要挂在界面上（小尺寸预览）
                PiPLayerHost(layer: pip.displayLayer)
                    .frame(width: 180, height: 320)
                    .background(Color.black)
                    .cornerRadius(12)

                HStack(spacing: 12) {
                    Button {
                        // 状态由 PiPManager 的真实回调决定，界面不预先声称已打开。
                        pip.start()
                    } label: {
                        Label("打开悬浮窗", systemImage: "pip.enter")
                            .frame(maxWidth: .infinity, minHeight: 56)
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        pip.stop()
                    } label: {
                        Label("关闭", systemImage: "pip.exit").frame(minHeight: 56)
                    }
                    .buttonStyle(.bordered)
                }

                Text("说明：银行类 App 和部分视频 App 会把屏幕藏起来不让读，这是苹果的限制，任何翻译软件都一样。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding()
        }
        .onAppear {
            pip.prepare()
            // 后台音频模式保活：PiP 悬浮期间 App 需要继续处理帧
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        .onReceive(timer) { _ in pollSharedStore() }
        .translationTask(config) { session in
            let texts = pendingTexts
            guard !texts.isEmpty else { return }
            var newTranslations: [String: String] = [:]
            for text in texts {
                if let response = try? await session.translate(text) {
                    newTranslations[text] = response.targetText
                }
            }
            let result = newTranslations
            await MainActor.run {
                translations.merge(result) { _, new in new }
                renderLatestFrame()
            }
        }
    }

    private func pollSharedStore() {
        sharedChannelOK = SharedConfig.isSharedContainerAvailable
        guard let snapshot = SharedStore.readSnapshot() else { return }
        lastFrameDate = Date(timeIntervalSince1970: snapshot.timestamp)
        lastItemCount = snapshot.items.count
        guard snapshot.timestamp > lastTimestamp else { return }
        lastTimestamp = snapshot.timestamp

        let untranslated = snapshot.items.map(\.text).filter { translations[$0] == nil }
        if !untranslated.isEmpty {
            pendingTexts = Array(Set(untranslated))
            if config == nil {
                config = TranslationSession.Configuration(
                    source: Locale.Language(identifier: "en"),
                    target: Locale.Language(identifier: "zh-Hans"))
            } else {
                config?.invalidate()
            }
        }
        renderLatestFrame(items: snapshot.items)
    }

    private func renderLatestFrame(items: [OCRItem]? = nil) {
        guard let data = SharedStore.readFrameData(),
              let frame = UIImage(data: data) else { return }
        let ocrItems = items ?? SharedStore.readSnapshot()?.items ?? []
        let composed = OverlayRenderer.render(frame: frame, items: ocrItems,
                                              translations: translations)
        pip.enqueue(image: composed)
    }
}

/// 系统广播选择按钮（指定只显示我们的广播扩展）
struct BroadcastPickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let view = RPSystemBroadcastPickerView(
            frame: CGRect(x: 0, y: 0, width: 72, height: 72))
        view.preferredExtension = SharedConfig.broadcastExtensionBundleID
        view.showsMicrophoneButton = false
        return view
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

/// 把 PiP 画面层挂进 SwiftUI。用 layoutSubviews 同步 layer 尺寸，
/// 避免 SwiftUI 首次布局时 bounds 为零、之后 layer 尺寸不再更新导致预览全黑。
struct PiPLayerHost: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    func makeUIView(context: Context) -> PiPLayerHostView {
        let view = PiPLayerHostView()
        view.backgroundColor = .black
        view.hostedLayer = layer
        layer.videoGravity = .resizeAspect
        view.layer.addSublayer(layer)
        return view
    }
    func updateUIView(_ uiView: PiPLayerHostView, context: Context) {
        if uiView.hostedLayer !== layer {
            uiView.hostedLayer = layer
            layer.videoGravity = .resizeAspect
            uiView.layer.addSublayer(layer)
        }
        uiView.setNeedsLayout()
    }
}

final class PiPLayerHostView: UIView {
    var hostedLayer: AVSampleBufferDisplayLayer?
    override func layoutSubviews() {
        super.layoutSubviews()
        hostedLayer?.frame = bounds
    }
}
