import SwiftUI
import SwiftData

@main
struct MuseTranslateApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .onAppear { FrameHub.shared.start() }
        }
        .modelContainer(for: TranslationRecord.self)
    }
}

struct ContentView: View {
    @State private var selection = 0
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var pip = PiPManager.shared

    var body: some View {
        TabView(selection: $selection) {
            VoiceTranslateView()
                .tabItem { Label("说话翻译", systemImage: "mic.fill") }
                .tag(0)
            ScreenTranslateView()
                .tabItem { Label("屏幕翻译", systemImage: "rectangle.on.rectangle") }
                .tag(1)
            GuideView()
                .tabItem { Label("屏幕指引", systemImage: "hand.point.up.left.fill") }
                .tag(2)
            HistoryView()
                .tabItem { Label("记录", systemImage: "clock.arrow.circlepath") }
                .tag(3)
        }
        .font(.system(size: 19))
        // PiP 画面层宿主挂在根部：翻译/指引两页共用同一个，
        // 切页不重新挂载、不互相抢（build 10 宿主只在翻译页，
        // 指引页开悬浮窗黑屏刷新不出来，就是这个原因）。
        // 只在翻译/指引页显示右下角小窗，点穿不挡操作。
        .overlay(alignment: .bottomTrailing) {
            if selection == 1 || selection == 2 {
                VStack(spacing: 4) {
                    PiPLayerHost(layer: pip.displayLayer)
                        .frame(width: 72, height: 128)
                        .background(Color.black)
                        .cornerRadius(10)
                    Text("悬浮窗画面")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.trailing, 12)
                .padding(.bottom, 96)
                .allowsHitTesting(false)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // 切回 App 就自动关悬浮窗（翻译/指引统一），
            // 不让它一直飘着；想再开手动点，不会自动再弹。
            if phase == .active { pip.stop() }
        }
    }
}
