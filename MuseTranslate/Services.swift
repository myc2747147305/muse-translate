import Foundation
import Speech
import AVFoundation
import UIKit

// MARK: - 中文语音识别

final class SpeechService: ObservableObject {
    @Published var transcript: String = ""
    @Published var isRecording: Bool = false
    @Published var errorMessage: String?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var task: SFSpeechRecognitionTask?
    private let engine = AVAudioEngine()

    func requestPermissions() {
        SFSpeechRecognizer.requestAuthorization { _ in }
        AVAudioApplication.requestRecordPermission { _ in }
    }

    func start() {
        guard let recognizer, recognizer.isAvailable, !isRecording else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.duckOthers, .defaultToSpeaker])
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                request.append(buffer)
            }
            engine.prepare()
            try engine.start()
            isRecording = true
            transcript = ""
            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                DispatchQueue.main.async {
                    if let result { self?.transcript = result.bestTranscription.formattedString }
                    if error != nil { self?.stop() }
                }
            }
        } catch {
            errorMessage = "录音启动失败：\(error.localizedDescription)"
        }
    }

    func stop() {
        guard isRecording else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        task?.finish()
        task = nil
        isRecording = false
    }
}

// MARK: - 英文朗读（可读给 Siri）
//
// 真机反馈：立即朗读时用户来不及唤醒 Siri——先唤醒再切 App，Siri 会退出；
// 先点朗读再唤醒，开头已被错过。所以读给 Siri 改为延迟约 3 秒朗读，
// 给用户长按侧边键唤醒 Siri 的时间；「慢速」仍立即朗读，供自己跟读。
// 注意：同机扬声器播放再被同机麦克风拾取，有回声消除影响，Siri 不保证能识别。

final class SpeakerService: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    /// 延迟朗读倒计时剩余秒数；nil 表示没有在倒计时。
    @Published private(set) var countdownSeconds: Int?
    @Published private(set) var isSpeaking = false
    @Published private(set) var statusText = ""

    private let synthesizer = AVSpeechSynthesizer()
    private var countdownWorkItems: [DispatchWorkItem] = []
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var generation = 0
    private var pendingText: String?
    private var speakRetryCount = 0

    override init() {
        super.init()
        synthesizer.delegate = self
        // Siri 唤醒会打断本 App 的音频会话。只记录/恢复，绝不因此取消倒计时。
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification, object: nil)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    /// 延迟朗读英文：先倒计时，留出唤醒 Siri 的时间，到点才开口。
    /// 长按侧边键会让 App resign active 甚至进后台，所以全程用
    /// beginBackgroundTask 保活，倒计时跑在全局队列，不依赖界面 runloop。
    func speakEnglishDelayed(_ text: String, delaySeconds: Int = 3) {
        cancelCountdown(updateStatus: false)
        synthesizer.stopSpeaking(at: .immediate)
        generation += 1
        let gen = generation
        pendingText = text
        speakRetryCount = 0
        isSpeaking = false
        countdownSeconds = delaySeconds
        statusText = "\(delaySeconds) 秒后朗读，现在长按侧边键唤醒 Siri"
        beginBackgroundTaskIfNeeded()
        for elapsed in 1..<delaySeconds {
            let item = DispatchWorkItem { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.generation == gen, self.countdownSeconds != nil else { return }
                    self.countdownSeconds = delaySeconds - elapsed
                    self.statusText = "\(delaySeconds - elapsed) 秒后朗读，现在长按侧边键唤醒 Siri"
                }
            }
            countdownWorkItems.append(item)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + Double(elapsed), execute: item)
        }
        let speakItem = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                self.countdownSeconds = nil
                self.countdownWorkItems.removeAll()
                self.speakEnglishNow(text, slow: false, generation: gen)
            }
        }
        countdownWorkItems.append(speakItem)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + Double(delaySeconds), execute: speakItem)
    }

    /// 取消倒计时（也停掉正在朗读的声音）。只有用户再点按钮才走这里。
    func cancelDelayedSpeech() {
        generation += 1
        pendingText = nil
        cancelCountdown(updateStatus: false)
        synthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
        statusText = "已取消朗读"
        endBackgroundTask()
    }

    private func cancelCountdown(updateStatus: Bool) {
        countdownWorkItems.forEach { $0.cancel() }
        countdownWorkItems.removeAll()
        countdownSeconds = nil
        if updateStatus { statusText = "" }
    }

    /// 立即朗读英文（慢速跟读用；也会取消未到点的延迟朗读）。
    func speakEnglish(_ text: String, slow: Bool = false) {
        generation += 1
        pendingText = text
        speakRetryCount = 0
        cancelCountdown(updateStatus: false)
        beginBackgroundTaskIfNeeded()
        speakEnglishNow(text, slow: slow, generation: generation)
    }

    private func speakEnglishNow(_ text: String, slow: Bool, generation gen: Int) {
        // 到点时 Siri 可能已占用音频会话，必须重新激活播放会话再开口；
        // 激活失败或开口后没在说话，就稍等重试，避免“按了却不读”。
        let sessionReady = preparePlaybackSession()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.bestEnglishVoice()
        utterance.rate = slow ? 0.32 : 0.42
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        utterance.preUtteranceDelay = 0.15
        utterance.postUtteranceDelay = 0.1
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
        isSpeaking = true
        statusText = "正在朗读…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.generation == gen, self.pendingText == text else { return }
            if !self.synthesizer.isSpeaking && self.speakRetryCount < 2 {
                self.speakRetryCount += 1
                self.statusText = sessionReady ? "正在重新朗读…" : "音频被 Siri 占用，正在重试朗读…"
                self.speakEnglishNow(text, slow: slow, generation: gen)
            }
        }
    }

    func speakChinese(_ text: String) {
        generation += 1
        pendingText = nil
        cancelCountdown(updateStatus: false)
        preparePlaybackSession()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.48
        utterance.volume = 1.0
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
        isSpeaking = true
        statusText = "正在朗读中文…"
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch type {
            case .began:
                // 不取消倒计时；到点 speakEnglishNow 会重新激活会话。
                if self.countdownSeconds != nil {
                    self.statusText = "Siri 已唤醒，马上朗读…"
                }
            case .ended:
                if self.isSpeaking { _ = self.preparePlaybackSession() }
            @unknown default:
                break
            }
        }
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "MuseTranslateDelayedSpeech") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    // MARK: AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isSpeaking = false
            self.pendingText = nil
            if self.countdownSeconds == nil { self.statusText = "朗读完成" }
            self.endBackgroundTask()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isSpeaking = false
            // 重试时会先 stopSpeaking 触发 didCancel，此时不要结束保活。
            if self.pendingText == nil { self.endBackgroundTask() }
        }
    }

    /// 朗读前切回播放会话并尽量走扬声器，避免录音后残留 playAndRecord /
    /// 听筒路由导致声音太小、Siri 听不清。返回会话是否激活成功。
    @discardableResult
    private func preparePlaybackSession() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try session.setActive(true)
            // overrideOutputAudioPort 主要对 playAndRecord 有效；playback 下
            // 默认走扬声器，这里调用失败也无妨（耳机连接时仍走耳机）。
            try? session.overrideOutputAudioPort(.speaker)
            return true
        } catch {
            try? session.overrideOutputAudioPort(.speaker)
            return false
        }
    }

    /// 优先已安装的 premium / enhanced 美式英文嗓音，发音更自然、Siri 更容易识别；
    /// 没有才用系统默认 en-US。
    private static func bestEnglishVoice() -> AVSpeechSynthesisVoice? {
        let englishVoices = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == "en-US" }
        if let premium = englishVoices.first(where: { $0.quality == .premium }) {
            return premium
        }
        if let enhanced = englishVoices.first(where: { $0.quality == .enhanced }) {
            return enhanced
        }
        return AVSpeechSynthesisVoice(language: "en-US")
    }
}

// MARK: - 翻译接口
// 主路径用 Apple Translation framework（iOS 18+，在 SwiftUI 的 .translationTask 里调用）。
// 这里留一个可替换接口：将来接自有服务器/大模型时实现这个协议即可。

protocol TranslatorService {
    func translate(_ text: String, from source: String, to target: String) async throws -> String
}

/// 占位实现：Translation framework 不可用（语言包未下载等）时的兜底提示。
struct UnavailableTranslator: TranslatorService {
    func translate(_ text: String, from source: String, to target: String) async throws -> String {
        throw NSError(domain: "MuseTranslate", code: -1,
                      userInfo: [NSLocalizedDescriptionKey: "翻译语言包未就绪，请联网后在系统设置里下载中英文语言包再试。"])
    }
}

/// 云端翻译（build 13 预留接口）：用户在屏幕翻译页填了服务器地址后，
/// 整段文字发到自有中转服务器的 POST /translate，由服务器侧的大模型
/// 翻译，复杂句质量比本机 Apple Translation 好。没填地址就完全不用，
/// 走本机翻译；云端失败自动回退本机，不假装已接入。
/// 协议：POST {服务器地址}/translate，JSON {"text":"...","from":"en","to":"zh-Hans"}，
/// 可选 Authorization: Bearer <令牌>，返回 JSON {"translation":"..."}。
struct CloudTranslator: TranslatorService {
    var baseURLString: String
    var token: String

    func translate(_ text: String, from source: String, to target: String) async throws -> String {
        let base = baseURLString.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: base.hasSuffix("/") ? base + "translate" : base + "/translate"),
              url.scheme == "https" || url.scheme == "http" else {
            throw NSError(domain: "MuseTranslate", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "云端翻译服务器地址不对，请检查后重试。"])
        }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let trimmedToken = token.trimmingCharacters(in: .whitespaces)
        if !trimmedToken.isEmpty {
            request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "text": text, "from": source, "to": target
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let translation = object["translation"] as? String,
              !translation.isEmpty else {
            throw NSError(domain: "MuseTranslate", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "云端翻译没返回结果，已改用本机翻译。"])
        }
        return translation
    }
}
