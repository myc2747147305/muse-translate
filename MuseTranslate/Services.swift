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

final class SpeakerService: ObservableObject {
    private let synthesizer = AVSpeechSynthesizer()

    func speakEnglish(_ text: String, slow: Bool = false) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = slow ? 0.32 : 0.48
        utterance.volume = 1.0
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
    }

    func speakChinese(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.48
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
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
