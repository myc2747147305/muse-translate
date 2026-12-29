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
    @Published var isRunning = false
    @Published var status = "还没开始。填好服务器地址后，按下面步骤开启。"
    @Published var lastInstruction: GuideInstruction?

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
        status = "指引已开启：正在把屏幕画面发给缪斯…"
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick(base: base, token: token, session: session, onFrame: onFrame)
                try? await Task.sleep(nanoseconds: 1_500_000_000)  // 每 1.5 秒一轮
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if isRunning { status = "指引已停止，画面不再发送。" }
        isRunning = false
    }

    private func tick(base: URL, token: String, session: String,
                      onFrame: @escaping (UIImage, GuideInstruction?) -> Void) async {
        // 1) 取最新一帧：本机回环主通道优先，App Group 文件回退。
        let hubSnapshot = await MainActor.run { FrameHub.shared.latestSnapshot }
        let hubFrame = await MainActor.run { FrameHub.shared.latestFrameData }
        guard let snapshot = hubSnapshot ?? SharedStore.readSnapshot(),
              let frameData = hubFrame ?? SharedStore.readFrameData(),
              let frame = UIImage(data: frameData) else {
            await MainActor.run { status = "还没收到屏幕画面：请先点广播按钮开始读屏。" }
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
        await MainActor.run { onFrame(composed, instruction) }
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
    @StateObject private var guide = GuideService()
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

                Text("第二步：开始读屏").font(.title3.bold())
                BroadcastPickerView().frame(width: 72, height: 72)
                Text("点按钮选「缪斯屏幕翻译」开始广播。")
                    .foregroundStyle(.secondary)

                Text("第三步：开悬浮窗并开始指引").font(.title3.bold())
                // 注意：这里不再挂 PiP 画面层。画面层只能有一个父层，
                // 指引页和翻译页各挂一份会互相抢走，导致翻译页预览
                // 和悬浮窗全黑（build 9 真机实测）。画面层只挂在
                // 「屏幕翻译」页，指引共用同一个悬浮窗。
                Text(pip.frameDiagnosticText)
                    .font(.footnote).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button {
                        if session.isEmpty {
                            session = String(UUID().uuidString.prefix(8)).lowercased()
                        }
                        pip.start()
                        guide.start(serverURLString: serverURL, token: token,
                                    session: session) { image, _ in
                            pip.enqueue(image: image)
                        }
                    } label: {
                        Label("开始指引", systemImage: "hand.point.up.left.fill")
                            .frame(maxWidth: .infinity, minHeight: 56)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(serverURL.isEmpty)

                    Button {
                        guide.stop()
                        pip.stop()
                    } label: {
                        Label("停止", systemImage: "stop.fill").frame(minHeight: 56)
                    }
                    .buttonStyle(.bordered)
                }
                Text("开始后切到你想操作的 App，红圈指哪里就点哪里，听语音提示一步步来。")
                    .foregroundStyle(.secondary)

                Text("隐私提示").font(.title3.bold())
                Text("指引开启期间，你的屏幕画面会发送到上面填写的服务器，仅用于让缪斯看屏幕指路。不要在指引时打开银行、密码等敏感页面；不用时点「停止」，画面立即不再发送。")
                    .font(.footnote).foregroundStyle(.secondary)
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
