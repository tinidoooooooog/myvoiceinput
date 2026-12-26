import AppIntents
import Foundation

/// 動作按鈕入口：開啟 App 並開始錄音，結果複製到剪貼簿。
/// openAppWhenRun 會先把 App 帶到前景，所以離開 App 或鎖定螢幕時和 App 內錄音一樣會停。
/// 在「設定 → 動作按鈕」或捷徑 App 裡選「語音輸入」即可綁定。
struct StartDictationIntent: AppIntent {
    static var title: LocalizedStringResource = "語音輸入"
    static var description = IntentDescription("開始語音聽寫，整理後文字複製到剪貼簿")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        let engine = RecordingEngine.shared
        if engine.isRecording {
            engine.endDictation(copies: true)
        } else {
            engine.beginDictation(source: .action)
        }
        return .result()
    }
}

struct VoiceInputShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartDictationIntent(),
                    phrases: ["用 \(.applicationName) 語音輸入"],
                    shortTitle: "語音輸入",
                    systemImageName: "mic.fill")
    }
}
