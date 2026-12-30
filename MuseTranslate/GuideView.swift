import SwiftUI
import AVFoundation

/// 服务器返回的指引指令。x/y 为归一化坐标（原点左上，0~1）。
struct GuideInstruction: Codable {
    var text: String
    var x: Double?
    var y: Double?
    var action: String?   // "tap" / "wait" / "done" 等，缺省按 tap
}

/// 屏幕指引模式：把广播读到的屏幕画面上传到用户填写的服务器，
/// Muse 在服务器端看画面、返回「点哪里」的指令，
/// 本地在悬浮窗上画红圈+箭头，并用中文语音念出来。
final class GuideService: ObservableObject {
    /// 单例：翻译页开悬浮窗时要能停掉指引，避免两边抢同一个窗。
    static let shared = GuideService()
    @Published var isRunning = false
    @Published var isSelfTest = false
    @Published var status = "还没开始。服务器还没搭好时，先用自测模式试指引。"
    @Published var lastInstruction: GuideInstruction?
    /// 最近一帧指引合成图，界面预览用。
    @Published var lastComposedImage: UIImage?
    private var selfTestStep = 0
    private var selfTestTickCount = 0

    private var task: Task<Void, Never>?
    private let speaker = SpeakerService()
    private var lastSpokenText = ""
    private var lastFrameTimestamp: TimeInterval = 0

    func start(serverURLString: String, token: String, session: String,
               onFrame: @escaping (UIImage, GuideInstruction?) -> Void) {
        guard let base = URL(string: serverURLString.trimmingCharacters(in: .whitespaces)),
              base.scheme == "http" || base.scheme == "https" else {
            status = "服务器地址不对，要以 http:// 或 https:// 开头。"
            return
        }
        stop()
        isRunning = true
        isSelfTest = false
        status = "指引已开启：正在把屏幕画面发给缪斯…"
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick(base: base, token: token, session: session, onFrame: onFrame)
                try? await Task.sleep(nanoseconds: 1_500_000_000)  // 每 1.5 秒一轮
            }
        }
    }

    /// 自测模式：不连服务器、不发送画面。本地画一张模拟设置页，
    /// 红圈箭头依次指向每一行并语音念出，用来验证悬浮窗画面、
    /// 坐标绘制、语音和停止逻辑。服务器搭好后切回服务器模式。
    func startSelfTest(onFrame: @escaping (UIImage, GuideInstruction?) -> Void) {
        stop()
        isRunning = true
        isSelfTest = true
        selfTestStep = 0
        selfTestTickCount = 0
        lastSpokenText = ""
        status = "自测模式运行中（不连服务器、不发送画面）：红圈会依次指向模拟页面的每一行。"
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.selfTestTick(onFrame: onFrame)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    private static let selfTestSteps: [GuideInstruction] = [
        GuideInstruction(text: "自测 1/4：点 Wi-Fi 这一行", x: 0.5, y: 0.30, action: "tap"),
        GuideInstruction(text: "自测 2/4：再点蓝牙这一行", x: 0.5, y: 0.45, action: "tap"),
        GuideInstruction(text: "自测 3/4：然后点通用这一行", x: 0.5, y: 0.60, action: "tap"),
        GuideInstruction(text: "自测 4/4：最后点下面的开始按钮", x: 0.5, y: 0.82, action: "tap")
    ]

    private func selfTestTick(onFrame: @escaping (UIImage, GuideInstruction?) -> Void) async {
        // 每步停留约 3 秒（2 个 tick），方便看清红圈位置。
        if selfTestTickCount > 0, selfTestTickCount % 2 == 0 {
            selfTestStep = (selfTestStep + 1) % Self.selfTestSteps.count
        }
        selfTestTickCount += 1
        let instruction = Self.selfTestSteps[selfTestStep]
        let composed = GuideRenderer.render(frame: GuideRenderer.syntheticScreen(),
                                            instruction: instruction)
        await MainActor.run {
            lastInstruction = instruction
            lastComposedImage = composed
            status = "自测模式（不连服务器）：\(instruction.text)"
            if instruction.text != lastSpokenText {
                lastSpokenText = instruction.text
                speaker.speakChinese(instruction.text)
            }
            onFrame(composed, instruction)
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if isRunning {
            status = isSelfTest ? "自测已停止。" : "指引已停止，画面不再发送。"
        }
        isRunning = false
        isSelfTest = false
        lastSpokenText = ""
        lastFrameTimestamp = 0
    }

    private func tick(base: URL, token: String, session: String,
                      onFrame: @escaping (UIImage, GuideInstruction?) -> Void) async {
        // 1) 取最新一帧：本机回环主通道优先，App Group 文件回退。
        let hubSnapshot = await MainActor.run { FrameHub.shared.latestSnapshot }
        let hubFrame = await MainActor.run { FrameHub.shared.latestFrameData }
        guard let snapshot = hubSnapshot ?? SharedStore.readSnapshot(),
              let frameData = hubFrame ?? SharedStore.readFrameData(),
              let frame = UIImage(data: frameData) else {
            await MainActor.run {
                status = "还没收到屏幕画面：请先点广播按钮开始读屏。"
                onFrame(GuideRenderer.waitingImage(), nil)
            }
            return
        }
        // 画面超过 6 秒没更新 = 广播已停。不要拿旧帧冒充实时画面
        // （表现为悬浮窗冻住/刷新不出来），明确提示重开广播。
        if Date().timeIntervalSince1970 - snapshot.timestamp > 6 {
            await MainActor.run {
                status = "广播画面停了：请点上面的广播按钮，重新选「缪斯屏幕翻译」开始广播，画面会自动恢复，不用重启 App。"
                onFrame(GuideRenderer.waitingImage(), nil)
            }
            return
        }
        // 自家界面检测：广播拍到的主要是缪斯翻译自己时（用户在
        // App 里+悬浮窗同屏），冻结上一帧指引图，不上传、不再
        // 合成含悬浮窗的画面喂回去，避免无限套娃（build 14）。
        let ownUIMarkers = ["缪斯翻译", "屏幕指引", "悬浮窗", "一键恢复",
                            "开始自测", "开始指引", "指引模式", "开始读屏"]
        let markerHits = ownUIMarkers.filter { marker in
            snapshot.items.contains { $0.text.contains(marker) }
        }.count
        if markerHits >= 2 {
            await MainActor.run {
                status = "检测到自家界面（防套娃）：已冻结上一帧指引，切到别的 App 自动恢复。"
                if let frozen = lastComposedImage {
                    onFrame(frozen, lastInstruction)
                }
            }
            return
        }
        let isNewFrame = snapshot.timestamp > lastFrameTimestamp
        if isNewFrame {
            lastFrameTimestamp = snapshot.timestamp
            await uploadFrame(frameData, base: base, token: token, session: session)
        }
        // 2) 拉取指令
        if let instruction = await fetchInstruction(base: base, token: token, session: session) {
            await MainActor.run {
                lastInstruction = instruction
                status = "缪斯说：\(instruction.text)"
                if instruction.text != lastSpokenText, !instruction.text.isEmpty {
                    lastSpokenText = instruction.text
                    speaker.speakChinese(instruction.text)
                }
            }
        }
        // 3) 合成图（截图 + 红圈箭头 + 指令文字）喂给悬浮窗
        let instruction = await MainActor.run { lastInstruction }
        let composed = GuideRenderer.render(frame: frame, instruction: instruction)
        await MainActor.run {
            lastComposedImage = composed
            onFrame(composed, instruction)
        }
    }

    private func uploadFrame(_ jpeg: Data, base: URL, token: String, session: String) async {
        var request = URLRequest(url: base.appendingPathComponent("frame"))
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.setValue(session, forHTTPHeaderField: "X-Session")
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = jpeg
        request.timeoutInterval = 10
        _ = try? await URLSession.shared.data(for: request)
    }

    private func fetchInstruction(base: URL, token: String, session: String) async -> GuideInstruction? {
        var components = URLComponents(url: base.appendingPathComponent("instruction"),
                                       resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "session", value: session)]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(GuideInstruction.self, from: data)
    }
}

/// 在截图上画指引标记：红色圆圈圈住目标 + 箭头指向 + 底部指令文字条
enum GuideRenderer {
    /// 自测模式的模拟设置页（720×1280），行位置与自测步骤坐标对齐。
    static func syntheticScreen() -> UIImage {
        let size = CGSize(width: 720, height: 1280)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            UIColor(red: 0.95, green: 0.95, blue: 0.97, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            ("设置（自测模拟页）" as NSString).draw(
                at: CGPoint(x: 40, y: 90),
                withAttributes: [.font: UIFont.systemFont(ofSize: 56, weight: .bold),
                                 .foregroundColor: UIColor.black])
            let rows: [(String, CGFloat)] = [("Wi-Fi", 0.30), ("蓝牙", 0.45), ("通用", 0.60)]
            for (label, yRatio) in rows {
                let cy = yRatio * size.height
                let rect = CGRect(x: 40, y: cy - 62, width: size.width - 80, height: 124)
                UIColor.white.setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: 20).fill()
                (label as NSString).draw(
                    at: CGPoint(x: 76, y: cy - 32),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 52),
                                     .foregroundColor: UIColor.black])
                ("›" as NSString).draw(
                    at: CGPoint(x: size.width - 110, y: cy - 36),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 60),
                                     .foregroundColor: UIColor.gray])
            }
            let btnY = 0.82 * size.height
            let btn = CGRect(x: 40, y: btnY - 62, width: size.width - 80, height: 124)
            UIColor.systemBlue.setFill()
            UIBezierPath(roundedRect: btn, cornerRadius: 24).fill()
            let btnText = "开始" as NSString
            let btnAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 54, weight: .bold),
                .foregroundColor: UIColor.white]
            let btnSize = btnText.size(withAttributes: btnAttrs)
            btnText.draw(at: CGPoint(x: (size.width - btnSize.width) / 2, y: btnY - 36),
                         withAttributes: btnAttrs)
        }
    }

    /// 等待画面占位图（广播未开始/已停时显示，不黑屏）。
    static func waitingImage() -> UIImage {
        let size = CGSize(width: 720, height: 1280)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            UIColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let text = "屏幕指引等待画面…\n请开始广播读屏" as NSString
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineSpacing = 16
            text.draw(in: CGRect(x: 60, y: 520, width: size.width - 120, height: 300),
                      withAttributes: [
                        .font: UIFont.systemFont(ofSize: 46, weight: .medium),
                        .foregroundColor: UIColor(white: 0.9, alpha: 1),
                        .paragraphStyle: style])
        }
    }

    static func render(frame: UIImage, instruction: GuideInstruction?) -> UIImage {
        let size = frame.size
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            frame.draw(in: CGRect(origin: .zero, size: size))
            guard let instruction else { return }

            if let x = instruction.x, let y = instruction.y {
                let point = CGPoint(x: x * size.width, y: y * size.height)
                let radius: CGFloat = max(26, size.width * 0.055)
                let cg = ctx.cgContext
                // 红圈（双层，白描边打底更醒目）
                for (color, width) in [(UIColor.white, radius * 0.30),
                                       (UIColor.systemRed, radius * 0.20)] {
                    cg.setStrokeColor(color.cgColor)
                    cg.setLineWidth(width)
                    cg.strokeEllipse(in: CGRect(x: point.x - radius, y: point.y - radius,
                                                width: radius * 2, height: radius * 2))
                }
                // 箭头：从左下方斜指圆心（靠边时自动翻方向）
                let dirX: CGFloat = point.x > size.width * 0.5 ? -1 : 1
                let dirY: CGFloat = point.y > size.height * 0.5 ? -1 : 1
                let tail = CGPoint(x: point.x + dirX * radius * 3.2,
                                   y: point.y + dirY * radius * 3.2)
                let head = CGPoint(x: point.x + dirX * radius * 1.15,
                                   y: point.y + dirY * radius * 1.15)
                cg.setStrokeColor(UIColor.systemRed.cgColor)
                cg.setFillColor(UIColor.systemRed.cgColor)
                cg.setLineWidth(radius * 0.22)
                cg.setLineCap(.round)
                cg.move(to: tail)
                cg.addLine(to: head)
                cg.strokePath()
                // 箭头头（三角形）
                let angle = atan2(head.y - tail.y, head.x - tail.x)
                let headLen = radius * 0.9
                for delta in [CGFloat.pi * 0.82, -CGFloat.pi * 0.82] {
                    cg.move(to: head)
                    cg.addLine(to: CGPoint(x: head.x + headLen * cos(angle + delta),
                                           y: head.y + headLen * sin(angle + delta)))
                }
                cg.setLineWidth(radius * 0.22)
                cg.strokePath()
                // 圆心小点
                cg.fillEllipse(in: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8))
            }

            // 底部文字条
            if !instruction.text.isEmpty {
                let fontSize: CGFloat = max(20, size.width * 0.045)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: .bold),
                    .foregroundColor: UIColor.white
                ]
                let text = instruction.text as NSString
                let maxWidth = size.width - 32
                let textSize = text.boundingRect(
                    with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin], attributes: attrs, context: nil).size
                let barHeight = textSize.height + 24
                let bar = CGRect(x: 8, y: size.height - barHeight - 8,
                                 width: size.width - 16, height: barHeight)
                ctx.cgContext.setFillColor(UIColor.black.withAlphaComponent(0.82).cgColor)
                UIBezierPath(roundedRect: bar, cornerRadius: 14).fill()
                text.draw(in: CGRect(x: bar.minX + 12, y: bar.minY + 12,
                                     width: maxWidth, height: textSize.height),
                          withAttributes: attrs)
            }
        }
    }
}

struct GuideView: View {
    // 与屏幕翻译共用同一个 PiP 单例和本机回环帧通道，切 tab 不释放悬浮窗。
    @ObservedObject private var pip = PiPManager.shared
    @ObservedObject private var frameHub = FrameHub.shared
    @ObservedObject private var guide = GuideService.shared
    /// guideMode: selftest=自测模式（默认，服务器未搭好先试这个）；
    /// server=服务器模式（画面发给缪斯服务器看）。
    @AppStorage("guideMode") private var guideMode = "selftest"
    @AppStorage("guideServerURL") private var serverURL = ""
    @AppStorage("guideToken") private var token = ""
    @AppStorage("guideSession") private var session = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("屏幕指引").font(.title.bold())
                Text("开启后，缪斯能实时看到你的屏幕，在悬浮窗里用红圈和箭头指出该点哪里，并用中文语音告诉你。")
                    .foregroundStyle(.secondary)
                Text(guide.status).font(.title3.bold())
                Text("诊断：\(frameHub.statusText) · \(pip.statusText)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Picker("指引模式", selection: $guideMode) {
                    Text("自测模式（不用服务器）").tag("selftest")
                    Text("服务器模式").tag("server")
                }
                .pickerStyle(.segmented)
                Text(guideMode == "selftest"
                     ? "自测模式：不连服务器、不发送画面。悬浮窗里会出现一张模拟设置页，红圈依次指每一行并语音念出，用来先验证指引好不好用。服务器搭好后切到服务器模式。"
                     : "服务器模式：把屏幕画面发到下面填的服务器，缪斯在服务器端看画面返回指令。")
                    .font(.footnote).foregroundStyle(.secondary)

                if guideMode == "server" {
                Text("第一步：填服务器").font(.title3.bold())
                TextField("服务器地址，如 https://example.com", text: $serverURL)
                    .textFieldStyle(.roundedBorder)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .keyboardType(.URL)
                SecureField("令牌（没有可不填）", text: $token)
                    .textFieldStyle(.roundedBorder)
                Text("会话号：\(session.isEmpty ? "（自动生成）" : session)")
                    .font(.footnote).foregroundStyle(.secondary)
                }

                Text(guideMode == "selftest" ? "第一步（可跳过）：开始读屏" : "第二步：开始读屏")
                    .font(.title3.bold())
                BroadcastPickerView().frame(width: 72, height: 72)
                Text(guideMode == "selftest"
                     ? "自测不用广播也能试；想连广播一起试就点按钮选「缪斯屏幕翻译」开始广播。"
                     : "点按钮选「缪斯屏幕翻译」开始广播。")
                    .foregroundStyle(.secondary)

                Text(guideMode == "selftest" ? "第二步：开悬浮窗并开始自测" : "第三步：开悬浮窗并开始指引")
                    .font(.title3.bold())
                // PiP 画面层挂在 App 根部右下角小窗，翻译/指引共用，
                // 切页不重新挂载、不互相抢（build 10 把宿主只放翻译页，
                // 指引页开窗时宿主不在当前页，表现为黑屏刷新不出来）。
                // 悬浮窗开着时藏起预览图：广播会把预览图+悬浮窗
                // 一起拍回去再合成，无限套娃（build 14 真机反馈）。
                if pip.isActive {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.black)
                        .frame(width: 180, height: 320)
                        .overlay {
                            Text("悬浮窗开着\n预览图先藏起来\n防套娃")
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.white)
                        }
                    Text("指引预览图（悬浮窗开着时隐藏）")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if let preview = guide.lastComposedImage {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 180, height: 320)
                        .background(Color.black)
                        .cornerRadius(12)
                    Text("指引预览图（和悬浮窗里一样）")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text(pip.frameDiagnosticText)
                    .font(.footnote).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button {
                        // 先占用悬浮窗（清空旧帧+占位图）再启动，
                        // 避免翻译的最后一帧或黑屏留在窗里。
                        pip.start(for: .guide)
                        if guideMode == "selftest" {
                            guide.startSelfTest { image, _ in
                                pip.enqueue(image: image, from: .guide)
                            }
                        } else {
                            if session.isEmpty {
                                session = String(UUID().uuidString.prefix(8)).lowercased()
                            }
                            guide.start(serverURLString: serverURL, token: token,
                                        session: session) { image, _ in
                                pip.enqueue(image: image, from: .guide)
                            }
                        }
                    } label: {
                        Label(guideMode == "selftest" ? "开始自测" : "开始指引",
                              systemImage: "hand.point.up.left.fill")
                            .frame(maxWidth: .infinity, minHeight: 56)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(guideMode == "server" && serverURL.isEmpty)

                    Button {
                        guide.stop()
                        pip.stop()
                        pip.release(.guide)
                    } label: {
                        Label("停止", systemImage: "stop.fill").frame(minHeight: 56)
                    }
                    .buttonStyle(.bordered)
                }
                Text(guideMode == "selftest"
                     ? "开始后切到别的 App，悬浮窗里红圈依次指模拟页的 Wi-Fi、蓝牙、通用、开始按钮，每步有语音。双指捏合可以缩放悬浮窗，拖动可以换位置。点「停止」立即停。"
                     : "开始后切到你想操作的 App，红圈指哪里就点哪里，听语音提示一步步来。双指捏合可以缩放悬浮窗。")
                    .foregroundStyle(.secondary)

                Button {
                    // 一键恢复：重置悬浮窗和本机通道；指引保持当前模式重开。
                    FrameHub.shared.restart()
                    pip.reset()
                    pip.start(for: .guide)
                    if guide.isSelfTest {
                        guide.startSelfTest { image, _ in
                            pip.enqueue(image: image, from: .guide)
                        }
                    }
                } label: {
                    Label("画面不对？一键恢复", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.bordered)

                if guideMode == "server" {
                    Text("隐私提示").font(.title3.bold())
                    Text("指引开启期间，你的屏幕画面会发送到上面填写的服务器，仅用于让缪斯看屏幕指路。不要在指引时打开银行、密码等敏感页面；不用时点「停止」，画面立即不再发送。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding()
        }
        .onAppear {
            FrameHub.shared.start()
            pip.prepare()
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }
}
