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
    @State private var notice: String?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        .overlay(alignment: .top) {
            if let notice {
                Text(notice)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .background(Color.ink, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(.horizontal, 16).padding(.top, 6)
                    .onTapGesture { self.notice = nil }
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.84), value: notice)
        .task(id: notice) {
            guard let notice else { return }
            AccessibilityNotification.Announcement(notice).post()
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { self.notice = nil }
        }
        .onChange(of: scenePhase) { showNotice() }
        .onReceive(engine.$state.receive(on: DispatchQueue.main)) { _ in showNotice() }
        // 切到別的分頁就是離開說話頁；動作按鈕可能在別的分頁啟動，要先帶到說話頁
        .onChange(of: tab) { if tab != .speak { engine.leftApp() } }
        .onChange(of: engine.isRecording) { if engine.isRecording, engine.source == .action { tab = .speak } }
        // 鍵盤上的「開啟待命」會打開這個連結
        .onOpenURL { url in
            guard url.scheme == "voiceinput", url.host() == "standby" else { return }
            tab = .speak
            cameFromKeyboard = true
            engine.setStandby(true)
        }
    }

    /// 自動結束後說一聲。鍵盤和 App 共用同一句，誰先出現就由誰說。
    private func showNotice() {
        guard scenePhase == .active, !engine.isRecording else { return }
        SharedStore.recoverDrafts()
        guard let new = SharedStore.takeNotice() else { return }
        notice = new
    }
}
