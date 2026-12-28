import SwiftUI
import ReplayKit
import Translation
import AVFoundation

struct ScreenTranslateView: View {
    @StateObject private var pip = PiPManager()
    @State private var translations: [String: String] = [:]
    @State private var pendingTexts: [String] = []
    @State private var config: TranslationSession.Configuration?
    @State private var status: String = "先点下面的广播按钮开始读屏，再开悬浮窗，然后切到别的 App，译文会浮在上面。"
    @State private var lastTimestamp: TimeInterval = 0
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("屏幕实时翻译").font(.title.bold())
                Text(status).foregroundStyle(.secondary)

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
                        pip.start()
                        status = "悬浮窗已打开，切到别的 App 试试。把小窗滑到屏幕边缘可以藏起来，拉回来继续看。"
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
        guard let snapshot = SharedStore.readSnapshot(),
              snapshot.timestamp > lastTimestamp else { return }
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

/// 把 PiP 画面层挂进 SwiftUI
struct PiPLayerHost: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        layer.frame = view.bounds
        layer.videoGravity = .resizeAspect
        view.layer.addSublayer(layer)
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        layer.frame = uiView.bounds
    }
}
