import SwiftUI

@main
struct VoiceInputApp: App {
    init() {
        Settings.migratePlaintextKeys()
        Settings.migrateASRModel()
        SharedStore.removeOldContext()
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            if let preview = UIPreview.requested {
                UIPreview(name: preview)
            } else {
                RootView()
            }
            #else
            RootView()
            #endif
        }
    }
}

enum AppTab: Hashable { case speak, history, vocabulary, settings }

struct RootView: View {
    @StateObject private var engine = RecordingEngine.shared
    @State private var tab: AppTab
    @State private var cameFromKeyboard = false

    init(tab: AppTab = .speak) { _tab = State(initialValue: tab) }

    var body: some View {
        TabView(selection: $tab) {
            SpeakView(tab: $tab, cameFromKeyboard: $cameFromKeyboard)
                .tabItem { Label("說話", systemImage: "mic.fill") }.tag(AppTab.speak)
            HistoryView()
                .tabItem { Label("歷史", systemImage: "clock.fill") }.tag(AppTab.history)
            VocabularyView()
                .tabItem { Label("詞彙", systemImage: "text.book.closed.fill") }.tag(AppTab.vocabulary)
            SettingsView()
                .tabItem { Label("設定", systemImage: "gearshape.fill") }.tag(AppTab.settings)
        }
        .tint(.ink)
        .environmentObject(engine)
        // 鍵盤上的「開啟待命」會打開這個連結
        .onOpenURL { url in
            guard url.scheme == "voiceinput", url.host() == "standby" else { return }
            tab = .speak
            cameFromKeyboard = true
            engine.setStandby(true)
        }
    }
}
