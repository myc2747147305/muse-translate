import SwiftUI
import SwiftData
import Translation

struct VoiceTranslateView: View {
    @Environment(\.modelContext) private var modelContext
    @StateObject private var speech = SpeechService()
    @StateObject private var speaker = SpeakerService()

    @State private var chineseInput: String = ""
    @State private var englishOutput: String = ""
    @State private var englishInput: String = ""
    @State private var chineseOutput: String = ""
    @State private var status: String = ""

    @State private var zhToEnConfig: TranslationSession.Configuration?
    @State private var enToZhConfig: TranslationSession.Configuration?
    @State private var pendingChinese: String = ""
    @State private var pendingEnglish: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("说中文，出英文").font(.title.bold())

                Text(speech.isRecording ? "正在听…说完点停止" : "点麦克风，说你想对 Siri 说的话")
                    .foregroundStyle(.secondary)

                Button {
                    if speech.isRecording {
                        speech.stop()
                        chineseInput = speech.transcript
                        translateChinese()
                    } else {
                        speech.requestPermissions()
                        speech.start()
                    }
                } label: {
                    Label(speech.isRecording ? "停止" : "开始说话",
                          systemImage: speech.isRecording ? "stop.circle.fill" : "mic.circle.fill")
                        .font(.title2.bold())
                        .frame(maxWidth: .infinity, minHeight: 64)
                }
                .buttonStyle(.borderedProminent)

                if !speech.transcript.isEmpty {
                    Text("听到：\(speech.transcript)").font(.title3)
                }

                HStack {
                    TextField("也可以打字输入中文", text: $chineseInput, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(.title3)
                    Button("翻译") { translateChinese() }
                        .buttonStyle(.borderedProminent)
                }

                if !englishOutput.isEmpty {
                    Text(englishOutput)
                        .font(.system(size: 34, weight: .bold))
                        .textSelection(.enabled)
                    HStack(spacing: 12) {
                        Button {
                            speaker.speakEnglish(englishOutput)
                        } label: {
                            Label("朗读英文（读给 Siri）", systemImage: "speaker.wave.3.fill")
                                .frame(maxWidth: .infinity, minHeight: 56)
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            speaker.speakEnglish(englishOutput, slow: true)
                        } label: {
                            Label("慢速", systemImage: "tortoise.fill")
                                .frame(minHeight: 56)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            UIPasteboard.general.string = englishOutput
                            status = "英文已复制"
                        } label: {
                            Label("复制", systemImage: "doc.on.doc")
                                .frame(minHeight: 56)
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Divider()

                Text("英文翻中文").font(.title2.bold())
                HStack {
                    TextField("粘贴看不懂的英文", text: $englishInput, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(.title3)
                    Button("翻译") { translateEnglish() }
                        .buttonStyle(.borderedProminent)
                }
                if !chineseOutput.isEmpty {
                    Text(chineseOutput)
                        .font(.system(size: 28, weight: .semibold))
                        .textSelection(.enabled)
                    Button {
                        speaker.speakChinese(chineseOutput)
                    } label: {
                        Label("朗读中文", systemImage: "speaker.wave.2.fill")
                    }
                    .buttonStyle(.bordered)
                }

                if !status.isEmpty {
                    Text(status).foregroundStyle(.secondary)
                }
            }
            .padding()
        }
        .translationTask(zhToEnConfig) { session in
            guard !pendingChinese.isEmpty else { return }
            do {
                let response = try await session.translate(pendingChinese)
                await MainActor.run {
                    englishOutput = response.targetText
                    modelContext.insert(TranslationRecord(chinese: pendingChinese,
                                                          english: response.targetText,
                                                          direction: "zh2en"))
                    status = ""
                }
            } catch {
                await MainActor.run { status = "翻译失败：\(error.localizedDescription)" }
            }
        }
        .translationTask(enToZhConfig) { session in
            guard !pendingEnglish.isEmpty else { return }
            do {
                let response = try await session.translate(pendingEnglish)
                await MainActor.run {
                    chineseOutput = response.targetText
                    modelContext.insert(TranslationRecord(chinese: response.targetText,
                                                          english: pendingEnglish,
                                                          direction: "en2zh"))
                    status = ""
                }
            } catch {
                await MainActor.run { status = "翻译失败：\(error.localizedDescription)" }
            }
        }
    }

    private func translateChinese() {
        let text = chineseInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        pendingChinese = text
        if zhToEnConfig == nil {
            zhToEnConfig = TranslationSession.Configuration(
                source: Locale.Language(identifier: "zh-Hans"),
                target: Locale.Language(identifier: "en"))
        } else {
            zhToEnConfig?.invalidate()
        }
    }

    private func translateEnglish() {
        let text = englishInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        pendingEnglish = text
        if enToZhConfig == nil {
            enToZhConfig = TranslationSession.Configuration(
                source: Locale.Language(identifier: "en"),
                target: Locale.Language(identifier: "zh-Hans"))
        } else {
            enToZhConfig?.invalidate()
        }
    }
}
