import SwiftUI
import ReplayKit
import Translation
import AVFoundation

struct ScreenTranslateView: View {
    // 单例保活：切 tab / 切 App 时悬浮窗不被释放。
    @ObservedObject private var pip = PiPManager.shared
    @ObservedObject private var frameHub = FrameHub.shared
    @State private var translations: [String: String] = [:]
    @State private var pendingTexts: [String] = []
    @State private var config: TranslationSession.Configuration?
    @State private var lastTimestamp: TimeInterval = 0
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
    @State private var lastSeenSequence: UInt64 = 0
@State private var latestItems: [OCRItem] = []
    @State private var latestFrameData: Data?
    /// 合成后的预览图（直接用 SwiftUI 显示，不经过 PiP 画面层，
    /// 这样预览有图而悬浮窗黑 = 画面层问题；预览也黑 = 解码/合成问题）。
    @State private var previewImage: UIImage?
    @State private var renderDiagnosticText = "渲染诊断：还没收到帧。"
    /// 悬浮窗显示模式：panel=译文面板（默认，不套娃）；
    /// screenshot=截图对照（译文盖原文位置，但悬浮窗会被广播拍到、套娃）。
    /// build 14 换新键名：旧键 translateDisplayMode 里存过的 screenshot
    /// 会盖掉默认值，导致用户没选也一直套娃（真机截图合成图 720×1564
    /// 就是截图对照模式）。新键默认 panel，旧值直接作废。
    @AppStorage("translateDisplayModeV2") private var displayMode = "panel"
    /// 截图对照模式下最后一帧「干净」合成图；检测到画面主要是自家
    /// 界面时冻结这一帧，不再把套娃画面喂回悬浮窗。
    @State private var lastCleanComposed: UIImage?
    @State private var lastTranslationAttempt: Date?
    /// 云端翻译（可选）：填了服务器地址才走 POST /translate，
    /// 没填就纯本机翻译。地址可与屏幕指引共用同一个中转服务器。
    @AppStorage("translateServerURL") private var cloudServerURL = ""
    @AppStorage("translateToken") private var cloudToken = ""
    @State private var cloudStatusText = ""
    @State private var cloudInFlight: Set<String> = []
    @State private var cloudFailedAt: [String: Date] = [:]

    private var diagnosticsText: String {
        // 本机回环是主通道；App Group 只作回退，一并报出来方便定位。
        "诊断：\(frameHub.statusText) · \(SharedConfig.sharedChannelStatusText)（回退）"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("屏幕实时翻译").font(.title.bold())
                Text("先点下面的广播按钮开始读屏，再开悬浮窗，然后切到别的 App，译文会浮在上面。")
                    .foregroundStyle(.secondary)
                Picker("悬浮窗显示模式", selection: $displayMode) {
                    Text("译文面板（不套娃）").tag("panel")
                    Text("截图对照（译文盖原文）").tag("screenshot")
                }
                .pickerStyle(.segmented)
                .onChange(of: displayMode) { _, _ in renderLatestFrame() }
                Text(displayMode == "panel"
                     ? "译文面板：悬浮窗只显示中文译文，不回放截图，所以不会套娃。长英文会先合并成整段再翻译，不再一行行切碎；菜单短词仍逐行。下面小字是英文原文。"
                     : "截图对照：译文盖在英文原位置，但广播会拍到悬浮窗本身，画面里会出现小窗套小窗。想清爽就切回译文面板。")
                    .font(.footnote).foregroundStyle(.secondary)
                Text(diagnosticsText)
                    .font(.footnote)
                    .foregroundStyle(frameHub.lastFrameDate == nil ? Color.red : Color.secondary)
                Text(pip.statusText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(renderDiagnosticText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(pip.frameDiagnosticText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Text("第一步：开始读屏").font(.title3.bold())
                BroadcastPickerView()
                    .frame(width: 72, height: 72)
                Text("点上面的按钮，选择「缪斯屏幕翻译」，点开始广播。系统会显示红色录制标记，这是苹果的规定。")
                    .foregroundStyle(.secondary)

                Text("第二步：打开悬浮窗").font(.title3.bold())
                // 左：合成预览图（SwiftUI 直接显示）；右：PiP 画面层本体。
                // 两边对照能一眼分清是解码/合成坏了还是画面层坏了。
                HStack(alignment: .top, spacing: 16) {
                    VStack(spacing: 6) {
                        // 悬浮窗开着时预览图必须藏起来：广播会把
                        // 「预览图+悬浮窗」一起拍回去再渲染，形成
                        // 无限套娃（build 14 真机反馈）。藏起来只留
                        // 占位文字，反馈环就断了。
                        if pip.isActive {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color.black)
                                .frame(width: 180, height: 320)
                                .overlay {
                                    Text("悬浮窗开着\n预览图先藏起来\n防套娃")
                                        .multilineTextAlignment(.center)
                                        .foregroundStyle(.white)
                                }
                        } else if let previewImage {
                            Image(uiImage: previewImage)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 180, height: 320)
                                .background(Color.black)
                                .cornerRadius(12)
                        } else {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color.black)
                                .frame(width: 180, height: 320)
                                .overlay {
                                    Text("还没收到画面")
                                        .foregroundStyle(.white)
                                }
                        }
                        Text("预览图").font(.footnote).foregroundStyle(.secondary)
                    }
                    VStack(spacing: 6) {
                        Text("悬浮窗画面层在屏幕右下角小窗，翻译和指引共用同一个，不再互相抢。")
                            .font(.footnote).foregroundStyle(.secondary)
                            .frame(width: 130)
                    }
                }

                HStack(spacing: 12) {
                    Button {
                        // 开翻译悬浮窗前先停指引，避免两边抢同一个窗。
                        GuideService.shared.stop()
                        pip.start(for: .translate)
                        renderLatestFrame()
                    } label: {
                        Label("打开悬浮窗", systemImage: "pip.enter")
                            .frame(maxWidth: .infinity, minHeight: 56)
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        pip.stop()
                    } label: {
                        Label("关闭悬浮窗", systemImage: "pip.exit").frame(minHeight: 56)
                    }
                    .buttonStyle(.bordered)
                }

                Text("小技巧：悬浮窗可以拖动换位置，双指捏合可以放大缩小（苹果系统控制大小，不能像安卓那样任意拉边框）。滑到屏幕边缘可以藏起来。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button {
                    // 一键恢复：重置悬浮窗和本机通道，广播扩展会自动重连。
                    FrameHub.shared.restart()
                    pip.reset()
                    pip.start(for: .translate)
                    renderLatestFrame()
                } label: {
                    Label("画面不对？一键恢复", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.bordered)
                Text("云端翻译（可选，复杂句更准）").font(.title3.bold())
                TextField("服务器地址，如 https://example.com（不填=本机翻译）", text: $cloudServerURL)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                SecureField("令牌（没有可不填）", text: $cloudToken)
                    .textFieldStyle(.roundedBorder)
                Text(cloudServerURL.trimmingCharacters(in: .whitespaces).isEmpty
                     ? "当前是本机翻译（苹果自带），不花流量、不用服务器，但复杂长句质量有限。填上中转服务器地址后，整段文字会发到服务器用大模型翻译，失败自动切回本机。"
                     : "云端翻译已启用：整段文字会发到你填的服务器翻译（请只填自己信任的服务器），失败自动切回本机翻译。")
                    .font(.footnote).foregroundStyle(.secondary)
                if !cloudStatusText.isEmpty {
                    Text(cloudStatusText).font(.footnote).foregroundStyle(.secondary)
                }
                Text("常见系统词用固定译法（如 General=通用、Accessibility=辅助功能），其余走机器翻译。")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("说明：银行类 App 和部分视频 App 会把屏幕藏起来不让读，这是苹果的限制，任何翻译软件都一样。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding()
        }
        .onAppear {
            FrameHub.shared.start()
            pip.prepare()
            // 后台音频模式保活：PiP 悬浮期间 App 需要继续处理帧
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        .onReceive(timer) { _ in pollFrames() }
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

    private func pollFrames() {
        // 看门狗：通道监听若已死掉，轮询时自动拉起（幂等）。
        FrameHub.shared.start()
        // 翻译重试：画面停住不动时没有新帧触发，未译完的词
        // 每 5 秒重试一次，不用用户动屏幕或重开 App。
        if !latestItems.isEmpty,
           neededTexts(for: latestItems).contains(where: { translations[$0] == nil }),
           lastTranslationAttempt.map({ Date().timeIntervalSince($0) > 5 }) ?? true {
            requestTranslations(for: latestItems)
        }
        // 广播停了（超过 6 秒没新帧）就自动关悬浮窗，不自己再弹。
        if pip.isActive, let last = frameHub.lastFrameDate,
           Date().timeIntervalSince(last) > 6 {
            pip.stop()
        }
        // 主通道：本机回环收到的最新帧。
        if frameHub.frameSequence != lastSeenSequence,
           let snapshot = frameHub.latestSnapshot,
           let frameData = frameHub.latestFrameData {
            lastSeenSequence = frameHub.frameSequence
            latestItems = snapshot.items
            latestFrameData = frameData
            process(snapshot: snapshot)
            return
        }
        // 回退：App Group 文件（免费签名下通常不可用）。
        guard let snapshot = SharedStore.readSnapshot(),
              snapshot.timestamp > lastTimestamp else { return }
        latestItems = snapshot.items
        latestFrameData = SharedStore.readFrameData()
        process(snapshot: snapshot)
    }

    private func process(snapshot: OCRSnapshot) {
        guard snapshot.timestamp > lastTimestamp else {
            renderLatestFrame(items: snapshot.items)
            return
        }
        lastTimestamp = snapshot.timestamp

        requestTranslations(for: snapshot.items)
        renderLatestFrame(items: snapshot.items)
    }

    /// 当前模式需要翻译的文本：面板模式按合并后的段落整段译；
    /// 截图对照模式还要逐行译（标签贴原文位置）。
    private func neededTexts(for items: [OCRItem]) -> [String] {
        var texts = TextBlocks.makeBlocks(from: items).map(\.text)
        if displayMode == "screenshot" {
            texts += TextBlocks.filteredLines(items).map(\.text)
        }
        var seen = Set<String>()
        return texts.filter { seen.insert($0).inserted }
    }

    /// 先查系统词固定译法表；填了云端服务器先走云端（整段大模型翻译），
    /// 云端失败或没填地址再走本机 Apple Translation。
    private func requestTranslations(for items: [OCRItem]) {
        let needed = neededTexts(for: items)
        var changed = false
        for text in needed where translations[text] == nil {
            if let fixed = SystemGlossary.lookup(text) {
                translations[text] = fixed
                changed = true
            }
        }
        if changed { renderLatestFrame(items: items) }
        // 缓存别无限涨：超过 500 条只留当前屏需要的。
        if translations.count > 500 {
            let keep = Set(needed)
            translations = translations.filter { keep.contains($0.key) }
        }
        let untranslated = needed.filter { translations[$0] == nil }
        guard !untranslated.isEmpty else { return }
        lastTranslationAttempt = Date()

        let server = cloudServerURL.trimmingCharacters(in: .whitespaces)
        if server.isEmpty {
            requestLocalTranslations(untranslated)
            return
        }
        // 云端：跳过正在请求和 30 秒内刚失败的，失败的回退本机。
        let now = Date()
        let cloudTexts = untranslated.filter {
            !cloudInFlight.contains($0)
                && (cloudFailedAt[$0].map { now.timeIntervalSince($0) > 30 } ?? true)
        }
        let localTexts = untranslated.filter { !cloudTexts.contains($0) && !cloudInFlight.contains($0) }
        if !localTexts.isEmpty { requestLocalTranslations(localTexts) }
        guard !cloudTexts.isEmpty else { return }
        cloudInFlight.formUnion(cloudTexts)
        let translator = CloudTranslator(baseURLString: server, token: cloudToken)
        Task {
            var cloudResults: [String: String] = [:]
            var failed: [String] = []
            for text in cloudTexts {
                if let result = try? await translator.translate(text, from: "en", to: "zh-Hans") {
                    cloudResults[text] = result
                } else {
                    failed.append(text)
                }
            }
            let results = cloudResults
            let failedTexts = failed
            await MainActor.run {
                cloudInFlight.subtract(cloudTexts)
                if !results.isEmpty {
                    translations.merge(results) { _, new in new }
                    cloudStatusText = "云端翻译正常（最近一次成功）。"
                }
                if !failedTexts.isEmpty {
                    for text in failedTexts { cloudFailedAt[text] = Date() }
                    cloudStatusText = "云端翻译没成功，已自动改用本机翻译。检查服务器地址或稍后再试。"
                    requestLocalTranslations(failedTexts)
                }
                renderLatestFrame()
            }
        }
    }

    private func requestLocalTranslations(_ texts: [String]) {
        let pending = texts.filter { translations[$0] == nil }
        guard !pending.isEmpty else { return }
        pendingTexts = Array(Set(pending))
        if config == nil {
            config = TranslationSession.Configuration(
                source: Locale.Language(identifier: "en"),
                target: Locale.Language(identifier: "zh-Hans"))
        } else {
            config?.invalidate()
        }
    }

    private func renderLatestFrame(items: [OCRItem]? = nil) {
        guard let data = latestFrameData ?? frameHub.latestFrameData
                ?? SharedStore.readFrameData() else {
            renderDiagnosticText = "渲染诊断：没有帧数据。"
            return
        }
        let kb = Double(data.count) / 1024
        guard let frame = UIImage(data: data) else {
            // JPEG 正常应以 FF D8 开头；把前几字节报出来方便定位包解析问题。
            let head = data.prefix(4).map { String(format: "%02X", $0) }.joined(separator: " ")
            renderDiagnosticText = String(
                format: "渲染诊断：帧 %.0f KB 但解码失败（开头字节 %@，正常应为 FF D8）。", kb, head)
            return
        }
        let ocrItems = items ?? latestItems
        // 自家界面检测：OCR 里出现多个自家标志词，说明广播拍到的
        // 主要是缪斯翻译自己（用户在 App 里+悬浮窗同屏）。
        let ownUIMarkers = ["缪斯翻译", "屏幕实时翻译", "悬浮窗", "一键恢复",
                            "译文面板", "截图对照", "渲染诊断", "画面层",
                            "开始读屏", "打开悬浮窗"]
        let markerHits = ownUIMarkers.filter { marker in
            ocrItems.contains { $0.text.contains(marker) }
        }.count
        let looksLikeOwnUI = markerHits >= 2
        if displayMode != "panel", looksLikeOwnUI, let frozen = lastCleanComposed {
            // 截图对照模式防套娃：冻结上一帧干净译文，不把含悬浮窗
            // 的画面再合成喂回去；切到别的 App 后标志词消失自动恢复。
            if !pip.isActive { previewImage = frozen }
            renderDiagnosticText = "渲染诊断：检测到自家界面（防套娃），已冻结上一帧译文，切到别的 App 自动恢复。"
            pip.enqueue(image: frozen, from: .translate)
            return
        }
        // 面板模式也把自家界面文字过滤掉，不翻译自己。
        let cleanItems = ocrItems.filter { item in
            !ownUIMarkers.contains { item.text.contains($0) }
        }
        let composed = displayMode == "panel"
            ? PanelRenderer.render(blocks: TextBlocks.makeBlocks(from: cleanItems),
                                   translations: translations)
            : OverlayRenderer.render(frame: frame,
                                     items: TextBlocks.filteredLines(cleanItems),
                                     translations: translations)
        if !looksLikeOwnUI { lastCleanComposed = composed }
        // 悬浮窗开着时不更新预览图（界面上也已隐藏），断反馈环。
        if !pip.isActive { previewImage = composed }
        let cw = composed.cgImage?.width ?? 0
        let ch = composed.cgImage?.height ?? 0
        renderDiagnosticText = String(
            format: "渲染诊断：帧 %.0f KB · 解码成功 · 原图 %d×%d · 合成图 %d×%d。",
            kb, Int(frame.size.width), Int(frame.size.height), cw, ch)
        pip.enqueue(image: composed, from: .translate)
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
