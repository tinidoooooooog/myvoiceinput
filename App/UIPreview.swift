#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import UserNotifications

/// 只在模擬器的 Debug 版存在，用假資料把每個畫面叫出來給 CI 截圖：
/// `simctl launch booted com.chechangche.voiceinput -uiPreview kb-demo`
struct UIPreview: View {
    static var requested: String? { UserDefaults.standard.string(forKey: "uiPreview") }

    static let raw = "嗯那個週六早上十點，不對，十一點在河濱公園碰面，然後幫我帶野餐墊"
    static let refined = "週六早上11點在河濱公園碰面，幫我帶野餐墊"

    let name: String

    init(name: String) {
        self.name = name
        Self.seed(name)
    }

    var body: some View {
        switch name {
        case "app-first", "app-result", "app-notice", "app-recording", "app-lifecycle": RootView()
        // 系統提示蓋在 App 上：真的權限詢問
        case "app-lifecycle-alert": RootView().task {
            try? await Task.sleep(for: .seconds(20))
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
        }
        case "app-notices": NavigationStack { NoticesView() }.tint(.ink)
        case "app-demo": RootView().task { await Self.playApp() }
        case "app-history": RootView(tab: .history)
        case "app-vocabulary": RootView(tab: .vocabulary)
        case "app-settings": RootView(tab: .settings)
        case "app-listening": NavigationStack {
            Form { ListeningSettings(draft: .constant(SettingsDraft())) }.navigationTitle("設定")
        }
        case "app-log": NavigationStack { RecordingLogView() }.tint(.ink)
        case "app-usage": usage(UsageView.Part.allCases)
        case "app-usage-details": usage([.details])
        case "app-usage-models": usage([.models])
        case "app-usage-rates": usage([.rates])
        case "app-usage-clear": usage([.clear])
        case "app-guide": KeyboardGuide()
        default: KeyboardStage(name: name)
        }
    }

    private func usage(_ parts: [UsageView.Part]) -> some View {
        NavigationStack { UsageView(parts: parts) }.tint(.ink).environmentObject(RecordingEngine.shared)
    }

    private static func seedUsage() {
        let store = UsageStore.shared, now = Date()
        store.clear()
        for i in 0..<45 {
            // 往前排到上個月；每 15 句有一次退回舊模型、沒有回傳用量
            let at = now.addingTimeInterval(-Double(i) * 64800), retried = i % 15 == 7
            store.addSentence(id: "s\(i)", seconds: 110, heard: true, at: at)
            store.add(id: "a\(i)", kind: .asr, model: retried ? Settings.legacyASRModel : Settings.defaultASRModel, region: .singapore,
                      usage: ModelUsage(input: 1600, output: 380, estimated: retried), at: at)
            store.add(id: "r\(i)", kind: .refine, model: Settings.defaultLLMModel, region: .singapore,
                      usage: ModelUsage(input: 1400, output: 360), at: at)
        }
        store.add(id: "other", kind: .refine, model: "my-own-model", region: .singapore, usage: ModelUsage(input: 700, output: 30), at: now)
    }

    private static func seedLog() {
        RecordingLog.clear()
        let samples: [(RecordingLog.Kind, String)] = [
            (.closed, ""), (.connection, "connection"), (.capture, "timeout"), (.permission, "NotAllowedError"), (.ok, ""),
        ]
        for (kind, detail) in samples {
            RecordingLog.update(kind.rawValue) {
                $0.kind = kind
                $0.detail = detail
                $0.freeMB = 120
                if kind == .ok || kind == .connection { $0.opened = 0.4; $0.released = true }
            }
        }
    }

    /// 像說話的音量：一字一頓，中間有停頓。
    static func speech(at t: TimeInterval) -> CGFloat {
        let phrase = t.truncatingRemainder(dividingBy: 2.6) < 2.1 ? 1.0 : 0.0
        let syllable = pow(abs(sin(t * 7.3)), 0.7) * (0.65 + 0.35 * sin(t * 2.1 + 1))
        return CGFloat(phrase * max(syllable, 0.08))
    }

    private static func seed(_ name: String) {
        guard name.hasPrefix("app-"), name != "app-guide" else { return }
        let first = name == "app-first"
        Settings.asrKey = first ? "" : "preview"
        Shared.defaults.set(!first, forKey: Shared.Key.keyboardReady)
        SharedStore.vocabulary = ["免拍字", "河濱公園", "野餐墊", "百煉"]
        SharedStore.clearHistory()
        if name == "app-notice" { SharedStore.saveNotice("已自動結束，內容在歷史紀錄") }
        if name.hasPrefix("app-lifecycle") {
            // LifecycleUITests 用真的麥克風和引擎，只有伺服器是假的
            Settings.testServer = "127.0.0.1:8765"
            Settings.asrModel = Settings.defaultASRModel + "#tail"
            Settings.refineEnabled = false
            SharedStore.clearHistory()
            RecordingLog.clear()
            return
        }
        if name == "app-log" { seedLog() }
        if name.hasPrefix("app-usage") || name == "app-settings" { seedUsage() }
        for item in [("報價單改成三百，三百五十元今天寄出", "報價單改成350元，今天寄出"),
                     ("呃我晚點到你們先點餐", "我晚點到，你們先點餐"), (raw, refined)] {
            SharedStore.appendHistory(transcript: item.0, refined: item.1)
        }
        var state = DictationState()
        if name == "app-result" {
            state.phase = .refined
            state.sessionID = "preview"
            state.transcript = raw
            state.refinedText = refined
            state.stopAt = 1
            state.transcriptAt = 1.6
            state.refinedAt = 2.4
            state.asrModel = Settings.asrModel
        }
        if name == "app-recording" {
            state.phase = .recording
            state.partialText = raw
            RecordingEngine.shared.isRecording = true
        }
        RecordingEngine.shared.state = state
        if name == "app-recording" {
            Task { @MainActor in
                let start = Date()
                while true {
                    RecordingEngine.shared.previewLevel(Float(speech(at: Date().timeIntervalSince(start))))
                    try? await Task.sleep(for: .milliseconds(80))
                }
            }
        }
    }

    @MainActor
    private static func playApp() async {
        let engine = RecordingEngine.shared
        try? await Task.sleep(for: .seconds(1.5))
        while !Task.isCancelled {
            var s = DictationState()
            s.phase = .recording
            s.sessionID = UUID().uuidString
            engine.isRecording = true
            engine.state = s
            let start = Date()
            while Date().timeIntervalSince(start) < 4.4 {
                let t = Date().timeIntervalSince(start)
                engine.previewLevel(Float(speech(at: t)))
                s.partialText = String(raw.prefix(Int(t / 4.2 * Double(raw.count))))
                engine.state = s
                try? await Task.sleep(for: .milliseconds(80))
            }
            engine.isRecording = false
            s.transcript = raw
            s.stopAt = 1; s.transcriptAt = 1.6
            s.phase = .refining
            engine.state = s
            try? await Task.sleep(for: .seconds(1.4))
            s.refinedText = refined
            s.refinedAt = 2.4
            s.phase = .refined
            engine.state = s
            try? await Task.sleep(for: .seconds(4))
        }
    }
}

/// 假的聊天畫面，底部放真的 KeyboardPanelView。
private struct KeyboardStage: View {
    let name: String
    @State private var text = ""
    @State private var screen: KeyboardPanelView.Screen = .idle("")
    @State private var undo = false
    @State private var putBack = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(["週六幾點碰面？", "要帶什麼嗎"], id: \.self) {
                    Text($0).padding(.horizontal, 14).padding(.vertical, 9)
                        .background(Color(uiColor: .systemGray5), in: RoundedRectangle(cornerRadius: 19))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(16)
            Text(text.isEmpty ? "訊息" : text)
                .foregroundStyle(text.isEmpty ? .tertiary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .overlay(RoundedRectangle(cornerRadius: 21).stroke(Color(uiColor: .separator)))
                .padding(12)
            PanelHost(name: name, screen: screen, canUndo: undo, canPutBack: putBack)
                .frame(height: name.hasPrefix("kb-compact") ? KeyboardPanelView.compactHeight : KeyboardPanelView.regularHeight)
                .padding(.bottom, 58)
                // 模擬系統鍵盤底色，實機由系統提供
                .background(Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
                    ? UIColor(white: 0.17, alpha: 1) : UIColor(red: 0.87, green: 0.875, blue: 0.89, alpha: 1) }),
                    in: UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26))
        }
        .ignoresSafeArea(edges: .bottom)
        .task { await run() }
    }

    private func run() async {
        switch name {
        case "kb-blocked": screen = .needsStandby("鍵盤收不到聲音，請開啟待命")
        case "kb-access": screen = .needsFullAccess
        case "kb-notice": screen = .idle("已自動結束，內容在歷史紀錄")
        case "kb-problem": screen = .problem("沒聽到內容，再說一次")
        case "kb-opening": screen = .opening
        case "kb-recording", "kb-listen-send", "kb-listen-globe", "kb-compact-recording": screen = .recording(quiet: false)
        case "kb-quiet": screen = .recording(quiet: true)
        case "kb-processing": screen = .processing
        case "kb-done":
            text = UIPreview.refined
            undo = true
        case "kb-putback": putBack = true
        case "kb-demo":
            try? await Task.sleep(for: .seconds(1.5))
            while !Task.isCancelled { await play() }
        default: break
        }
    }

    private func play() async {
        text = ""
        undo = false
        let start = Date()
        while Date().timeIntervalSince(start) < 4.4 {
            let t = Date().timeIntervalSince(start)
            screen = .recording(quiet: false)
            text = String(UIPreview.raw.prefix(Int(t / 4.2 * Double(UIPreview.raw.count))))
            try? await Task.sleep(for: .milliseconds(100))
        }
        screen = .processing
        try? await Task.sleep(for: .seconds(1.8))
        text = UIPreview.refined
        undo = true
        screen = .done("寫好了")
        try? await Task.sleep(for: .seconds(2.5))
    }
}

private struct PanelHost: UIViewRepresentable {
    let name: String
    let screen: KeyboardPanelView.Screen
    let canUndo: Bool
    let canPutBack: Bool

    func makeUIView(context: Context) -> KeyboardPanelView {
        let view = KeyboardPanelView()
        let start = Date()
        view.talk.levelProvider = { UIPreview.speech(at: Date().timeIntervalSince(start)) }
        if name == "kb-send" || name == "kb-listen-send" { view.returnTitle = "傳送"; view.returnSends = true }
        if name == "kb-globe" { view.showsGlobe = true; view.returnTitle = "下一個" }
        if name == "kb-listen-globe" { view.showsGlobe = true }
        view.render(screen, animated: false)
        return view
    }

    func updateUIView(_ view: KeyboardPanelView, context: Context) {
        view.canUndo = canUndo
        view.canPutBack = canPutBack
        view.render(screen)
    }
}
#endif
