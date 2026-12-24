import AppIntents
import Foundation

/// 動作按鈕入口：開啟 App 並開始錄音，結果複製到剪貼簿。
/// 在「設定 → 動作按鈕」或捷徑 App 裡選「語音輸入」即可綁定。
struct StartDictationIntent: AppIntent {
    static var title: LocalizedStringResource = "語音輸入"
    static var description = IntentDescription("開始語音聽寫，整理後文字複製到剪貼簿")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        Shared.defaults.set(true, forKey: Shared.Key.clipboardMode)
        let engine = RecordingEngine.shared
        if engine.isRecording {
            engine.endDictation()
        } else {
            engine.beginDictation()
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
