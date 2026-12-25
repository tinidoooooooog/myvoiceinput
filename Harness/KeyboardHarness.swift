import UIKit

/// 只給 UI check 用的測試 App，不會進 TestFlight。
/// 把真的 KeyboardViewController 掛在真的輸入框上，假扮主 App 送狀態，檢查文字最後對不對。
@main
final class HarnessDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: session.role)
        config.delegateClass = HarnessScene.self
        return config
    }
}

final class HarnessScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = HarnessController()
        window.makeKeyAndVisible()
        self.window = window
    }
}

private final class KeyboardTextView: UITextView {
    let keyboard = KeyboardViewController()
    override var inputViewController: UIInputViewController? { keyboard }
}

final class HarnessController: UIViewController {
    private let field = KeyboardTextView()
    private var results: [String] = []
    private var state = DictationState()

    private let before = "你好，"
    private let raw = "嗯那個明天三點，不對，四點開會"
    private let refined = "明天4點開會"

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        field.frame = CGRect(x: 16, y: 80, width: 340, height: 160)
        field.font = .preferredFont(forTextStyle: .title3)
        field.backgroundColor = .secondarySystemBackground
        view.addSubview(field)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 擴充裡由系統決定高度；App 內要自己允許
        (field.keyboard.view as? UIInputView)?.allowsSelfSizing = true
        field.keyboard.view.translatesAutoresizingMaskIntoConstraints = false
        field.becomeFirstResponder()
        Task { await run() }
    }

    private func run() async {
        for _ in 0..<20 where field.keyboard.viewIfLoaded?.window == nil { await wait(0.5) }
        check("鍵盤有載入", field.keyboard.viewIfLoaded?.window != nil)

        await dictate()
        send { $0.phase = .refined; $0.refinedText = self.refined }
        await wait(0.8)
        check("整理版換上，前文保留", field.text == before + refined)
        press("改回逐字稿")
        await wait(0.4)
        check("改回逐字稿", field.text == before + raw)

        await dictate()
        press("空白")
        send { $0.phase = .refined; $0.refinedText = self.refined }
        await wait(0.9)
        check("整理中打了字，不刪使用者的字", field.text == before + raw + " ")

        await dictate()
        field.selectedRange = NSRange(location: 1, length: 0)
        send { $0.phase = .refined; $0.refinedText = self.refined }
        await wait(0.9)
        check("整理中移動游標，不刪使用者的字", field.text == before + raw)

        await dictate()
        send { $0.phase = .transcript; $0.errorMessage = "整理失敗" }
        await wait(0.6)
        check("整理失敗留逐字稿", field.text == before + raw && orb?.mode == .idle)

        await start(speaks: false)
        send { $0.phase = .error; $0.errorMessage = "沒聽到內容，再說一次" }
        await wait(0.6)
        check("沒聽到時不動文字", field.text == before && orb?.mode == .idle)
        tapMic()
        await wait(0.3)
        check("出錯後點一次就能重錄", orb?.mode == .recording)
        tapMic()
        await wait(0.3)
        let waited = orb?.mode == .processing
        for _ in 0..<6 { SharedStore.beat(); await wait(1) }
        check("主 App 沒回應時不會卡住", waited && orb?.mode == .idle && field.text == before)

        await keyboardFollowUps()
        await engineTests()

        let failed = results.contains { $0.hasPrefix("FAIL") }
        results.append(failed ? "RESULT FAIL" : "RESULT PASS")
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("results.txt")
        try? results.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func keyboardFollowUps() async {
        await dictate()
        send { $0.transcript = self.raw + "記得帶電腦" }
        await wait(0.6)
        check("正式結果晚到，補上句尾", field.text == before + raw + "記得帶電腦")

        await dictate()
        let first = state.sessionID
        tapMic()
        state = DictationState()
        state.sessionID = UUID().uuidString
        send { $0.phase = .recording; $0.partialText = "第二句" }
        await wait(0.4)
        SharedStore.addLateRefined(sessionID: first, text: refined)
        await wait(0.6)
        check("連講兩句，第一句補整理", field.text == before + refined + "第二句")
        tapMic()
        send { $0.phase = .error; $0.errorMessage = "結束" }
        await wait(0.5)

        var calls = 0
        do {
            let token = DarwinNotify.observe(Shared.Notify.stateChanged) { calls += 1 }
            _ = token
        }
        for _ in 0..<50 { DarwinNotify.post(Shared.Notify.stateChanged) }
        await wait(0.3)
        check("鍵盤關掉後不再收到通知", calls == 0)
    }

    // MARK: - 真的錄音引擎＋假伺服器（scripts/mock-server.py）

    private func engineTests() async {
        Settings.testServer = "127.0.0.1:8765"
        Settings.asrKey = "test-key"
        check("API Key 存進 Keychain，不留明文",
              KeychainStore.get("asrKey") == "test-key" && Shared.defaults.string(forKey: "asrKeyFallback") == nil)
        SharedStore.clearHistory()

        await speak(asr: "count", llm: nil)
        await until { $0.phase == .transcript }
        checkEngine("錄音資料一個位元組都不少", engine.state.transcript == "收到169600")

        await speak(asr: "tail", llm: "echo")
        await until { $0.phase == .refined }
        checkEngine("按結束後才到的正式結果有收到", engine.state.refinedText == "整理：明天下午三點開會記得帶電腦")

        await speak(asr: "nofinal", llm: "echo")
        await until { $0.phase == .refined }
        checkEngine("按結束後才到的即時文字有收到", engine.state.refinedText == "整理：明天下午三點開會")

        await speak(asr: "tail", llm: "length")
        await until { $0.phase == .transcript && !$0.errorMessage.isEmpty }
        checkEngine("整理被截斷時保留完整逐字稿",
                    engine.state.transcript == "明天下午三點開會記得帶電腦" && engine.state.refinedText.isEmpty)

        await speak(asr: "drop", llm: "echo")
        await until { $0.phase == .refined }
        checkEngine("斷線後用錄音重送", engine.state.refinedText == "整理：重送成功")

        await speak(asr: "late", llm: "echo")
        await until { $0.phase == .refined || $0.phase == .error }
        checkEngine("連線很慢時繼續等，不丟掉整句", engine.state.refinedText == "整理：明天下午三點開會記得帶電腦")

        await speak(asr: "hang", llm: "echo")
        await until { $0.phase == .refined || $0.phase == .error }
        checkEngine("連線卡住時用錄音重送", engine.state.refinedText == "整理：重送成功")

        await speak(asr: "tail", llm: "slow")
        await until { $0.phase == .refining && $0.transcript.hasSuffix("電腦") }
        let first = engine.state.sessionID
        await speak(asr: "nofinal", llm: "echo")
        await until { $0.phase == .refined }
        await wait(2)
        checkEngine("連講兩句，兩句都進歷史",
                    SharedStore.loadHistory().contains { $0.refined == "整理：明天下午三點開會記得帶電腦（慢）" }
                    && SharedStore.lateRefined.contains([first, "整理：明天下午三點開會記得帶電腦（慢）"]))
    }

    private lazy var engine = RecordingEngine.shared

    private func speak(asr: String, llm: String?) async {
        Settings.asrModel = asr
        Settings.refineEnabled = llm != nil
        Settings.llmModel = llm ?? ""
        engine.startSession()
        // 從別的執行緒餵聲音，和真的錄音一樣
        await Task.detached {
            for _ in 0..<100 { RecordingEngine.shared.ingest(Data(count: 1600), loudness: 0.5) }
        }.value
        await wait(0.6)
        engine.endDictation()
    }

    private func until(_ done: (DictationState) -> Bool) async {
        for _ in 0..<250 where !done(engine.state) { await wait(0.1) }
    }

    private func checkEngine(_ name: String, _ ok: Bool) {
        let s = engine.state
        results.append("\(ok ? "ok  " : "FAIL") \(name)\(ok ? "" : "｜\(s.phase)｜\(s.partialText)｜\(s.transcript)｜\(s.refinedText)｜\(s.errorMessage)")")
    }

    private func start(speaks: Bool = true) async {
        // 等上一輪的提示收掉，並假裝主 App 還活著
        await wait(0.6)
        field.text = before
        field.selectedRange = NSRange(location: (before as NSString).length, length: 0)
        SharedStore.beat()
        await wait(0.2)
        tapMic()
        state = DictationState()
        state.sessionID = UUID().uuidString
        send { $0.phase = .recording }
        await wait(0.3)
        guard speaks else { return }
        send { $0.partialText = "嗯那個明天山點" }
        await wait(0.3)
        send { $0.partialText = "嗯那個明天三點，不對" }
        await wait(0.3)
        if orb?.mode != .recording { check("錄音中畫面", false) }
    }

    private func dictate() async {
        await start()
        tapMic()
        send { $0.phase = .finalizing }
        await wait(0.2)
        send { $0.phase = .transcript; $0.transcript = self.raw }
        send { $0.phase = .refining }
        await wait(0.6)
        if field.text != before + raw { check("逐字稿插入：\(field.text ?? "")", false) }
    }

    private func send(_ change: (inout DictationState) -> Void) {
        SharedStore.beat()
        change(&state)
        SharedStore.saveState(state)
    }

    private func check(_ name: String, _ ok: Bool) {
        results.append("\(ok ? "ok  " : "FAIL") \(name)\(ok ? "" : "｜實際：\(field.text ?? "")｜\(String(describing: orb?.mode))")")
    }

    private func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func find<T: UIView>(_ type: T.Type, in view: UIView? = nil, where match: (T) -> Bool = { _ in true }) -> T? {
        guard let root = view ?? field.keyboard.viewIfLoaded else { return nil }
        if let hit = root as? T, match(hit) { return hit }
        for child in root.subviews { if let hit = find(type, in: child, where: match) { return hit } }
        return nil
    }

    private var orb: MicOrbView? { find(MicOrbView.self) }
    private func tapMic() { orb?.sendActions(for: .touchUpInside) }
    private func press(_ label: String) {
        find(KeyButton.self) { $0.accessibilityLabel == label }?.sendActions(for: .touchUpInside)
    }
}
