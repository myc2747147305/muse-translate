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
    var body: some View {
        TabView {
            VoiceTranslateView()
                .tabItem { Label("说话翻译", systemImage: "mic.fill") }
            ScreenTranslateView()
                .tabItem { Label("屏幕翻译", systemImage: "rectangle.on.rectangle") }
            GuideView()
                .tabItem { Label("屏幕指引", systemImage: "hand.point.up.left.fill") }
            HistoryView()
                .tabItem { Label("记录", systemImage: "clock.arrow.circlepath") }
        }
        .font(.system(size: 19))
    }
}
