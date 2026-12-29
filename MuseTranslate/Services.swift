import Foundation
import Speech
import AVFoundation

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

final class SpeakerService: ObservableObject {
    /// 延迟朗读倒计时剩余秒数；nil 表示没有在倒计时。
    @Published private(set) var countdownSeconds: Int?

    private let synthesizer = AVSpeechSynthesizer()
    private var countdownWorkItems: [DispatchWorkItem] = []

    /// 延迟朗读英文：先倒计时，留出唤醒 Siri 的时间，到点才开口。
    func speakEnglishDelayed(_ text: String, delaySeconds: Int = 3) {
        cancelCountdown()
        synthesizer.stopSpeaking(at: .immediate)
        countdownSeconds = delaySeconds
        for elapsed in 1..<delaySeconds {
            let item = DispatchWorkItem { [weak self] in
                self?.countdownSeconds = delaySeconds - elapsed
            }
            countdownWorkItems.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(elapsed), execute: item)
        }
        let speakItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.countdownSeconds = nil
            self.countdownWorkItems.removeAll()
            self.speakEnglishNow(text, slow: false)
        }
        countdownWorkItems.append(speakItem)
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(delaySeconds), execute: speakItem)
    }

    /// 取消倒计时（也停掉正在朗读的声音）。
    func cancelDelayedSpeech() {
        cancelCountdown()
        synthesizer.stopSpeaking(at: .immediate)
    }

    private func cancelCountdown() {
        countdownWorkItems.forEach { $0.cancel() }
        countdownWorkItems.removeAll()
        countdownSeconds = nil
    }

    /// 立即朗读英文（慢速跟读用；也会取消未到点的延迟朗读）。
    func speakEnglish(_ text: String, slow: Bool = false) {
        cancelCountdown()
        speakEnglishNow(text, slow: slow)
    }

    private func speakEnglishNow(_ text: String, slow: Bool) {
        preparePlaybackSession()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.bestEnglishVoice()
        utterance.rate = slow ? 0.32 : 0.42
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        utterance.preUtteranceDelay = 0.15
        utterance.postUtteranceDelay = 0.1
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
    }

    func speakChinese(_ text: String) {
        cancelCountdown()
        preparePlaybackSession()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.48
        utterance.volume = 1.0
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
    }

    /// 朗读前切回播放会话并尽量走扬声器，避免录音后残留 playAndRecord /
    /// 听筒路由导致声音太小、Siri 听不清。
    private func preparePlaybackSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        // overrideOutputAudioPort 主要对 playAndRecord 有效；playback 下
        // 默认走扬声器，这里调用失败也无妨（耳机连接时仍走耳机）。
        try? session.overrideOutputAudioPort(.speaker)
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
