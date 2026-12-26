import AVFoundation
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
        window.rootViewController = CommandLine.arguments.contains("-host") ? HostController() : HarnessController()
        window.makeKeyAndVisible()
        self.window = window
    }
}

/// 在 App 裡沒有「完整取用」這回事，當作已經打開。
private final class AllowedKeyboard: KeyboardViewController {
    override var hasFullAccess: Bool { true }
}

private final class KeyboardTextView: UITextView {
    var keyboard: KeyboardViewController = AllowedKeyboard()
    var usesKeyboard = true
    override var inputViewController: UIInputViewController? { usesKeyboard ? keyboard : nil }
}

/// 給 LifecycleUITests 當「別的 App」：兩個輸入框，加上在同一個輸入框換對話。
final class HostController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let fields = ["A", "B"].map { name in
            let field = UITextField()
            field.accessibilityIdentifier = name
            field.placeholder = name
            field.borderStyle = .roundedRect
            return field
        }
        let next = UIButton(type: .system, primaryAction: UIAction(title: "換對話") { _ in fields[0].text = "別的對話" })
        let done = UIButton(type: .system, primaryAction: UIAction(title: "收鍵盤") { [weak self] _ in self?.view.endEditing(true) })
        let stack = UIStackView(arrangedSubviews: fields + [next, done])
        stack.axis = .vertical
        stack.spacing = 16
        stack.frame = CGRect(x: 16, y: 80, width: 340, height: 240)
        stack.distribution = .fillEqually
        view.addSubview(stack)
    }
}

final class HarnessController: UIViewController {
    private let field = KeyboardTextView()
    private let other = KeyboardTextView()   // 另一個輸入框，用同一個鍵盤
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
        other.keyboard = field.keyboard
        other.frame = CGRect(x: 16, y: 250, width: 340, height: 60)
        other.backgroundColor = .secondarySystemBackground
        view.addSubview(other)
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

        SharedStore.clearContext()
        await dictate()
        let shared = SharedStore.takeContext()
        check("點麥克風時帶上輸入框的文字", shared?.before == before)
        check("前文用一次就刪", SharedStore.takeContext() == nil)
        send { $0.phase = .refined; $0.refinedText = self.refined }
        await wait(0.8)
        check("整理版換上，前文保留", field.text == before + refined)
        press("改回逐字稿")
        await wait(0.4)
        check("改回逐字稿", field.text == before + raw)

        Settings.usesFieldContext = false
        await dictate()
        check("關掉前文開關，鍵盤就不寫", Shared.defaults.data(forKey: Shared.Key.inputContext) == nil)
        Settings.usesFieldContext = true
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
        await leavingTests()
        await directTests()

        let failed = results.contains { $0.hasPrefix("FAIL") }
        results.append(failed ? "RESULT FAIL" : "RESULT PASS")
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("results.txt")
        try? results.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        await tryRealMicrophone(url.deletingLastPathComponent().appendingPathComponent("microphone.txt"))
    }

    /// 真的開麥克風與降噪。模擬器不一定有收音裝置，所以只記錄，不算過或不過。
    private func tryRealMicrophone(_ url: URL) async {
        engine.setStandby(false)
        engine.openMicrophone = { [engine] in engine.startAudio(noiseReduction: $0) }
        engine.closeMicrophone = realClose
        var lines: [String] = []
        for wanted in [false, true] {
            Settings.noiseReduction = wanted
            engine.setStandby(true)
            await wait(1)
            // 真的收音 2 秒送到本機假伺服器，看開了降噪後聲音有沒有進來
            use(asr: "count", llm: nil)
            engine.startSession()
            await wait(2)
            engine.endDictation()
            await until { $0.phase == .transcript || $0.phase == .error }
            lines.append("\(engine.tapFormat?.channelCount ?? 0) 聲道 \(engine.tapFormat?.sampleRate ?? 0) Hz，\(engine.state.transcript) 位元組；" + "降噪設定 \(wanted)：待命 \(engine.standbyOn)，降噪開啟 \(engine.noiseReductionOn)，退回 \(engine.noiseReductionFailed)，\(engine.state.errorMessage)")
            engine.setStandby(false)
        }
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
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
        // 真的麥克風在 CI 不一定有；先換成假的，流程其餘部分都是真的
        realClose = engine.closeMicrophone
        engine.openMicrophone = { [unowned self] in self.opened.append($0); return $0 && self.noiseFails ? "假的失敗" : nil }
        engine.closeMicrophone = {}
        settingsTests()
        usageStoreTests()
        audioTests()
        Settings.testServer = "127.0.0.1:8765"
        Settings.asrKey = "test-key"
        check("API Key 存進 Keychain，不留明文",
              KeychainStore.get("asrKey") == "test-key" && Shared.defaults.string(forKey: "asrKeyFallback") == nil)
        SharedStore.clearHistory()

        await speak(asr: "count", llm: nil)
        await until { $0.phase == .transcript }
        checkEngine("錄音資料一個位元組都不少", engine.state.transcript == "收到169600")

        await recognitionTests()
        await contextTests()
        await noiseTests()
        await usageTests()
        Settings.asrModel = Settings.defaultASRModel

        await speak(asr: "tail", llm: "echo")
        await until { $0.phase == .refined }
        checkEngine("按結束後才到的正式結果有收到", engine.state.refinedText == "整理：明天下午三點開會記得帶電腦")

        await speak(asr: "nofinal", llm: "echo")
        await until { $0.phase == .refined }
        checkEngine("一直等不到正式結果就重送，補齊句尾", engine.state.refinedText == "整理：明天下午三點開會記得帶電腦")

        await speak(asr: "nofinal", llm: nil)
        await until { $0.phase == .transcript || $0.phase == .error }
        checkEngine("沒開整理時也會補齊句尾", engine.state.transcript == "明天下午三點開會記得帶電腦")

        await speak(asr: "tail", llm: "length")
        await until { $0.phase == .transcript && !$0.errorMessage.isEmpty }
        checkEngine("整理被截斷時保留完整逐字稿",
                    engine.state.transcript == "明天下午三點開會記得帶電腦" && engine.state.refinedText.isEmpty)

        usage.clear()
        await speak(asr: "drop", llm: "echo")
        await until { $0.phase == .refined }
        checkEngine("斷線後用錄音重送", engine.state.refinedText == "整理：重送成功")
        let resent = usage.report(nil)
        checkUsage("斷線重送：兩次辨識都記，句子只算一句",
                   lines(.asr, in: resent).first?.calls == 2 && resent.sentences == 1, resent)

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

    // MARK: - 離開就停：真的鍵盤＋真的引擎，麥克風一直有聲音進來

    private let head = "明天下午三點"
    private let full = "明天下午三點開會記得帶電腦"
    private let endedNotice = "已自動結束，內容在歷史紀錄"
    private var panel: KeyboardPanelView? { find(KeyboardPanelView.self) }

    private func received() async -> Int {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8765/received")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return -1 }
        return Int(String(decoding: data, as: UTF8.self)) ?? -1
    }

    private func resetForTalk(asr: String, llm: String?) {
        use(asr: asr, llm: llm)
        SharedStore.clearHistory()
        _ = SharedStore.takeNotice()
        field.text = before
        field.selectedRange = NSRange(location: (before as NSString).length, length: 0)
        other.text = "別的對話"
    }

    /// 用真的鍵盤開始說話，等即時文字出現在輸入框
    private func talk(_ asr: String = "tail", llm: String? = nil, shows text: String? = nil) async {
        resetForTalk(asr: asr, llm: llm)
        if !field.usesKeyboard {
            field.usesKeyboard = true
            field.reloadInputViews()
        }
        field.becomeFirstResponder()
        await wait(1)
        tapMic()
        for _ in 0..<80 where field.text != before + (text ?? head) { await wait(0.1) }
        await wait(0.4)
        if !engine.isRecording || engine.source != .keyboard || field.text != before + (text ?? head) {
            check("用鍵盤開始說話（\(asr)）", false)
        }
    }

    private func talkInApp(_ source: RecordingEngine.Source, asr: String = "tail") async {
        field.resignFirstResponder()
        resetForTalk(asr: asr, llm: nil)
        engine.beginDictation(source: source)
        await wait(1)
    }

    private func finished() async {
        await until { $0.phase == .refined || $0.phase == .error || ($0.phase == .transcript && !Settings.refineEnabled) }
        await wait(0.6)
    }

    private var shownNotice: String? {
        if let waiting = Shared.defaults.string(forKey: Shared.Key.notice) { return waiting }
        // 收起來的鍵盤還留著上一次的畫面，不算
        guard field.isFirstResponder || other.isFirstResponder, case .idle(let text) = panel?.screen,
              text != "點一下開始說話", text != "已自動結束" else { return nil }
        return text
    }

    /// 離開之後：時間內停、不再送聲音、內容進歷史、待命還在、別的地方沒被寫字、有提示。
    private func checkLeft(_ name: String, within limit: Double, field text: String? = nil, notice: String? = nil,
                           _ leave: () -> Void) async {
        let start = Date()
        leave()
        while engine.isRecording, -start.timeIntervalSinceNow < limit + 3 { await wait(0.02) }
        let took = -start.timeIntervalSinceNow
        await finished()
        let sent = await received()
        await wait(1.2)
        let later = await received()
        let saved = SharedStore.loadHistory().map(\.transcript)
        let ok = took <= limit && !engine.isRecording && sent > 0 && sent == later && saved == [full]
            && RecordingEngine.shared.standbyOn == !direct && !microphone.isCapturing
            && field.text == text ?? (before + head) && other.text == "別的對話" && shownNotice == notice ?? endedNotice
        results.append("\(ok ? "ok  " : "FAIL") \(name)（\(String(format: "%.1f", took)) 秒停）"
            + (ok ? "" : "｜送出 \(sent)→\(later)｜歷史 \(saved)｜待命 \(RecordingEngine.shared.standbyOn)｜鍵盤收音 \(microphone.isCapturing)｜\(field.text ?? "")｜\(other.text ?? "")｜\(shownNotice ?? "沒有提示")"))
    }

    private func checkStillRecording(_ name: String, seconds: Double) async {
        let sent = await received()
        await wait(seconds)
        let later = await received()
        results.append("\(engine.isRecording && later > sent ? "ok  " : "FAIL") \(name)")
    }

    private func leavingTests() async {
        let center = NotificationCenter.default
        note("沒有新的字，預設 60 秒結束", engine.silenceLimit == 60)
        engine.setStandby(true)
        let mic = Task.detached {
            while !Task.isCancelled {
                RecordingEngine.shared.ingest(Data(count: 1600), loudness: 0.5)
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { mic.cancel() }
        let idle = await received()
        await wait(1)
        let stillIdle = await received()
        note("待命時的聲音不送出", idle == stillIdle)

        await talk()
        await checkLeft("收起鍵盤就停", within: 0.5) { self.field.resignFirstResponder() }
        field.becomeFirstResponder()
        await wait(1)
        check("下次打開鍵盤有提示，也不補貼文字", panel?.screen == .idle(endedNotice) && field.text == before + head)

        await talk()
        await checkLeft("換到別的輸入法就停", within: 0.5) {
            self.field.usesKeyboard = false
            self.field.reloadInputViews()
        }

        await talk()
        await checkLeft("換到另一個輸入框就停", within: 0.6) { self.other.becomeFirstResponder() }

        await talk()
        await checkLeft("同一個輸入框換成別的對話就停", within: 2, field: "別的對話的草稿") { self.field.text = "別的對話的草稿" }

        await talk()
        await checkLeft("訊息送出、輸入框清空就停", within: 2, field: "") { self.field.text = "" }

        await talk()
        await checkLeft("換 App、回主畫面、鎖定螢幕（鍵盤收到進背景）就停", within: 0.5) {
            center.post(name: .NSExtensionHostDidEnterBackground, object: nil)
        }
        center.post(name: .NSExtensionHostWillEnterForeground, object: nil)

        await talk()
        center.post(name: .NSExtensionHostWillResignActive, object: nil)
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        await checkStillRecording("鍵盤錄音時拉下控制中心，不會停", seconds: 4)
        tapMic()
        await finished()
        check("之後照常結束並插入", field.text == before + full)

        await keyboardGoneTests()
        await appLeavingTests(center)
        await silenceTests()
        await afterLeavingTests()
        engine.setStandby(false)
    }

    // MARK: - 鍵盤直接錄音：真的鍵盤＋真的 WebKit 收音（模擬器裡的聲音由 WebKit 提供）

    private var microphone: WebMicrophone { field.keyboard.microphone }
    private var direct: Bool { engine === RecordingEngine.keyboard }

    private func reopen() async {
        field.resignFirstResponder()
        await wait(0.8)
        field.becomeFirstResponder()
        await wait(1.5)
    }

    /// 直接在收音頁面裡執行，用來製造故障
    private func page(_ script: String) { microphone.webView?.evaluateJavaScript(script + "; 0", completionHandler: nil) }

    private func ask(_ script: String) async -> String {
        await withCheckedContinuation { done in
            guard let web = microphone.webView else { return done.resume(returning: "沒有頁面") }
            web.evaluateJavaScript("String(\(script))") { value, error in
                done.resume(returning: value as? String ?? "\(String(describing: error))")
            }
        }
    }

    /// 按下、等真的開始收音；不看即時文字
    private func press(until seconds: Double) async {
        tapMic()
        for _ in 0..<80 where !engine.isRecording { await wait(0.1) }
        await wait(seconds)
    }

    private func directTests() async {
        engine = .keyboard
        defer { engine = .shared }
        RecordingLog.clear()
        note("鍵盤直接錄音預設開", Shared.defaults.object(forKey: "keyboardRecording") == nil && Settings.keyboardRecording)
        Settings.keyboardRecording = false
        await reopen()
        check("關掉實驗開關：照舊請使用者開待命，也不載入收音頁面",
              panel?.screen == .needsStandby("先開啟待命，才能說話") && microphone.webView == nil)
        Settings.keyboardRecording = true
        _ = SharedStore.takeNotice()
        field.resignFirstResponder()
        await wait(0.8)
        let empty = Memory.usedMB
        field.becomeFirstResponder()
        await wait(2)
        let loaded = Memory.usedMB
        check("沒開待命也能說話，還沒按之前不開麥克風",
              panel?.screen == .idle("點一下開始說話") && microphone.webView != nil && !microphone.isCapturing)

        usage.clear()
        await talk()
        check("鍵盤直接錄音，邊講邊出字；主 App 沒有動",
              field.text == before + head && microphone.isCapturing && orb?.mode == .recording
              && !RecordingEngine.shared.isRecording && !RecordingEngine.shared.standbyOn)
        let sent = await received()
        await wait(3)
        let rate = Double(await received() - sent) / 3
        note("收音沒有掉聲音（每秒 \(Int(rate)) 位元組，應為 32000）", abs(rate - 32000) < 4000)
        let recording = Memory.usedMB
        let silent = await ask("mic.heard && !mic.usesOutput")
        note("收音不必接喇叭輸出（\(silent)）", silent == "true")
        tapMic()
        let stop = Date()
        while microphone.isCapturing, -stop.timeIntervalSinceNow < 3 { await wait(0.02) }
        let took = -stop.timeIntervalSinceNow
        note("按結束就放開麥克風（\(String(format: "%.2f", took)) 秒）", took < 1)
        await finished()
        check("結束後補齊句尾", field.text == before + full)
        let once = usage.report(nil)
        checkUsage("鍵盤直接錄音只辨識一次、只算一句",
                   lines(.asr, in: once).first?.calls == 1 && once.sentences == 1 && once.seconds > 3
                   && SharedStore.loadHistory().map(\.transcript) == [full], once)
        let after = await received()
        await wait(1.5)
        let later = await received()
        note("結束後不再送聲音", after == later)
        let log = RecordingLog.all.first
        note("紀錄：\(log?.note ?? "沒有")", log?.kind == .ok && log?.released == true && log?.opened != nil)
        results.append("ok   記憶體（測試 App，不是鍵盤行程）：載入前 \(empty) MB，頁面載好 \(loaded) MB，錄音中 \(recording) MB")

        await directFlowTests()
        await directLeavingTests()
        await directFailureTests()
        draftTests()
    }

    private func directFlowTests() async {
        await talk(llm: "echo")
        tapMic()
        await finished()
        check("鍵盤直接錄音，整理版換上", field.text == before + "整理：" + full)
        press("改回逐字稿")
        await wait(0.4)
        check("鍵盤直接錄音，改回逐字稿", field.text == before + full)

        resetForTalk(asr: "params", llm: "context")
        await wait(1.5)
        await press(until: 1)
        tapMic()
        await finished()
        checkEngine("鍵盤直接錄音也讀前文",
                    engine.state.transcript == "near_meeting_16k|True|" + before && engine.state.refinedText == "有前文")

        usage.clear()
        resetForTalk(asr: "cut3", llm: nil)   // 約 2 秒時斷線
        await wait(1.5)
        await press(until: 3.5)
        tapMic()
        await finished()
        let bytes = Int(engine.state.transcript.dropFirst(2).prefix { $0.isNumber }) ?? 0
        checkEngine("鍵盤直接錄音，斷線後補送完整", engine.state.transcript.hasPrefix("補送") && bytes > 3 * 32000)
        note("斷線看得出是連線問題", RecordingLog.all.first?.kind == .connection)
        let cut = usage.report(nil)
        checkUsage("斷線補送照實算兩次、句子一句", lines(.asr, in: cut).first?.calls == 2 && cut.sentences == 1, cut)

        await talk()
        tapMic()
        await wait(0.1)
        tapMic()   // 上一句還在收尾，這一下不會開始新的
        check("收尾中再按不會又開麥克風", !engine.isRecording && orb?.mode == .processing)
        await finished()
    }

    private func directLeavingTests() async {
        let center = NotificationCenter.default
        await talk()
        await checkLeft("直接錄音：收起鍵盤就停", within: 0.5) { self.field.resignFirstResponder() }
        note("鍵盤收起來後收音頁面也拿掉", microphone.webView == nil)
        await talk()
        await checkLeft("直接錄音：換到別的輸入法就停", within: 0.5) {
            self.field.usesKeyboard = false
            self.field.reloadInputViews()
        }
        await talk()
        await checkLeft("直接錄音：換到另一個輸入框就停", within: 0.6) { self.other.becomeFirstResponder() }
        await talk()
        await checkLeft("直接錄音：換成別的對話就停", within: 2, field: "別的對話的草稿") { self.field.text = "別的對話的草稿" }
        await talk()
        await checkLeft("直接錄音：換 App、回主畫面、鎖定就停", within: 0.5) {
            center.post(name: .NSExtensionHostDidEnterBackground, object: nil)
        }
        center.post(name: .NSExtensionHostWillEnterForeground, object: nil)
        await wait(1)

        engine.silenceLimit = 2
        await talk()
        await checkLeft("直接錄音：一直沒有新的字就結束", within: 2.6, field: before + full,
                        notice: "太久沒說話，已結束並存進歷史") {}
        engine.silenceLimit = 60

        await talk()
        await checkLeft("直接錄音：來電或麥克風被拿走就停", within: 0.5) { self.page("end(mic, 'interrupted')") }
        note("看得出是收音問題", RecordingLog.all.first?.kind == .capture && RecordingLog.all.first?.detail == "interrupted")

        await talk()
        // 假裝鍵盤不再回覆，也收不到頁面的通知：只能靠頁面自己關
        page("window.savedTrack = mic.stream.getAudioTracks()[0]; mic.session = -1; Object.defineProperty(mic, 'answered', { get: () => -1e9, set() {} })")
        let cut = Date()
        var track = ""
        while track != "ended", engine.isRecording, -cut.timeIntervalSinceNow < 5 {
            await wait(0.1)
            track = await ask("savedTrack.readyState")
        }
        note("鍵盤沒有回應時，頁面自己關掉麥克風（\(String(format: "%.1f", -cut.timeIntervalSinceNow)) 秒，\(track)，WebKit 還在收音 \(microphone.isCapturing)）",
             track == "ended" && engine.isRecording)
        for _ in 0..<50 where engine.isRecording { await wait(0.1) }
        await finished()
        check("一直沒有聲音進來就結束，內容進歷史",
              !engine.isRecording && SharedStore.loadHistory().map(\.transcript) == [full] && RecordingLog.all.first?.detail == "no-audio")
    }

    private func directFailureTests() async {
        let main = RecordingEngine.shared
        resetForTalk(asr: "tail", llm: nil)
        await reopen()
        page("navigator.mediaDevices.getUserMedia = () => new Promise(() => {})")
        await wait(0.3)
        tapMic()
        await wait(0.5)
        check("開麥克風時有說明", panel?.screen == .processing("正在開麥克風"))
        tapMic()
        await wait(0.5)
        check("還沒開好就再按一下是取消", panel?.screen == .idle("點一下開始說話") && !engine.isRecording)
        tapMic()
        await wait(WebMicrophone.openLimit + 0.5)
        check("麥克風一直開不了就請使用者開待命",
              panel?.screen == .needsStandby("鍵盤收不到聲音，請開啟待命") && field.text == before && !microphone.isCapturing)
        note("看得出是等太久", RecordingLog.all.first?.kind == .capture && RecordingLog.all.first?.detail == "timeout")

        await reopen()
        check("下次打開鍵盤會再試一次", panel?.screen == .idle("點一下開始說話"))
        page("navigator.mediaDevices.getUserMedia = () => Promise.reject(new DOMException('', 'NotAllowedError'))")
        await wait(0.3)
        tapMic()
        await wait(1)
        check("WebKit 不給麥克風就請使用者開待命", panel?.screen == .needsStandby("鍵盤收不到聲音，請開啟待命"))

        main.setStandby(true)
        await wait(0.8)
        check("開了待命就能用", panel?.screen == .idle("點一下開始說話"))
        tapMic()
        for _ in 0..<30 where !main.isRecording { await wait(0.1) }
        await wait(0.5)
        note("待命開著就只由主 App 錄，鍵盤不收音", main.isRecording && !engine.isRecording && !microphone.isCapturing)
        tapMic()
        await wait(3)
        await reopen()
        note("待命開著就不載入收音頁面", microphone.webView == nil)
        main.setStandby(false)
    }

    private func draftTests() {
        SharedStore.clearHistory()
        RecordingLog.clear()
        _ = SharedStore.takeNotice()
        let now = ProcessInfo.processInfo.systemUptime
        SharedStore.save(.init(id: "a", text: head, recording: true, pid: 1, at: now))
        SharedStore.recoverDrafts()
        note("別的鍵盤還在錄，不去動它", SharedStore.loadHistory().isEmpty)
        SharedStore.save(.init(id: "a", text: head, recording: true, pid: 1, at: now - 10))
        SharedStore.save(.init(id: "b", text: "", recording: false, pid: 1, at: now - 10))
        SharedStore.recoverDrafts()
        SharedStore.recoverDrafts()
        note("鍵盤被關掉，已辨識的字救進歷史一次，並記下是被系統關掉",
             SharedStore.loadHistory().map(\.transcript) == [head] && RecordingLog.all.map(\.kind) == [.closed])
        SharedStore.appendHistory(id: "a", transcript: full, refined: full)
        note("其實只是被暫停、後來收完，換成完整版而不是多一筆", SharedStore.loadHistory().map(\.transcript) == [full])
        let saved = Shared.defaults.data(forKey: "recordingLogs") ?? Data()
        note("錄音紀錄裡沒有說話內容", !saved.isEmpty && !String(decoding: saved, as: UTF8.self).contains(head))
    }

    private func keyboardGoneTests() async {
        field.resignFirstResponder()
        await wait(0.5)
        resetForTalk(asr: "tail", llm: nil)
        field.text = before + head
        // 鍵盤行程不見了：沒有任何通知，只是不再報到
        engine.startSession(source: .keyboard)
        for _ in 0..<2 {
            SharedStore.keyboardBeat = ProcessInfo.processInfo.systemUptime
            await wait(2)
        }
        note("鍵盤卡住 2 秒不會誤停", engine.isRecording)
        SharedStore.keyboardBeat = ProcessInfo.processInfo.systemUptime
        await checkLeft("鍵盤被系統關掉、沒送出通知也會停", within: 4) {}
    }

    private func appLeavingTests(_ center: NotificationCenter) async {
        for (source, name) in [(RecordingEngine.Source.app, "App 內"), (.action, "動作按鈕")] {
            await talkInApp(source)
            field.text = before + head
            center.post(name: UIApplication.willResignActiveNotification, object: nil)
            await checkStillRecording("\(name)錄音時只是短暫中斷，不會停", seconds: 1.5)
            await checkLeft("\(name)錄音時離開 App 就停", within: 0.3) {
                center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            }
            if source == .action { note("動作按鈕的結果有複製", engine.autoCopied && UIPasteboard.general.string == full) }
        }
        engine.actionButtonPressed()
        await wait(0.5)
        let began = engine.isRecording && engine.source == .action
        engine.actionButtonPressed()
        note("動作按鈕再按一次就結束", began && !engine.isRecording)
        await finished()
        await talk()
        field.resignFirstResponder()
        for _ in 0..<50 where engine.isRecording { await wait(0.02) }
        engine.actionButtonPressed()
        note("鍵盤錄音時按動作按鈕是結束，不會又開始錄", !engine.isRecording)
        await finished()

        await talkInApp(.app)
        field.text = before + head
        await checkLeft("切到別的分頁就停", within: 0.3) { self.engine.leftApp() }

        func call() {
            for type in [AVAudioSession.InterruptionType.began, .ended] {
                center.post(name: AVAudioSession.interruptionNotification, object: nil,
                            userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
            }
        }
        await talkInApp(.app)
        field.text = before + head
        await checkLeft("App 內錄音時來電就停，掛斷後恢復待命", within: 0.3) { call() }
        await talk()
        await checkLeft("鍵盤錄音時來電就停，鍵盤還在畫面上也不補字", within: 0.3) { call() }
    }

    private func silenceTests() async {
        engine.silenceLimit = 2
        defer { engine.silenceLimit = 60 }
        let notice = "太久沒說話，已結束並存進歷史"
        await talk()
        // 人還在原本的輸入框，所以照常插入
        await checkLeft("鍵盤：一直沒有新的字就結束", within: 2.6, field: before + full, notice: notice) {}

        for (source, name) in [(RecordingEngine.Source.app, "App 內"), (.action, "動作按鈕")] {
            await talkInApp(source)
            field.text = before + head
            await checkLeft("\(name)：一直沒有新的字就結束", within: 2.6, notice: notice) {}
        }

        await talkInApp(.app, asr: "quiet")
        await finished()
        note("完全沒聽到內容也會結束，提示照實說",
             !engine.isRecording && SharedStore.loadHistory().isEmpty && shownNotice == "太久沒說話，已自動結束")

        await talkInApp(.app, asr: "talk")
        await checkStillRecording("一直有新的字就不會結束", seconds: 4)
        engine.endDictation()
        await finished()

        engine.silenceLimit = 3
        await talkInApp(.app, asr: "cut2")   // 約 2 秒時斷線
        await wait(3.2)
        let stillOn = engine.isRecording
        await finished()
        let bytes = Int(engine.state.transcript.dropFirst(2)) ?? 0
        checkEngine("斷線時重新算時間，之後照樣結束且錄音完整", stillOn && !engine.isRecording && bytes > 4 * 32000)

        engine.silenceLimit = 2
        await talkInApp(.app, asr: "dead")
        await finished()
        checkEngine("一直連不上也會結束，錄音補送後進歷史",
                    !engine.isRecording && SharedStore.loadHistory().first?.transcript.hasPrefix("退回streaming") == true)
    }

    private func afterLeavingTests() async {
        await talk()
        other.becomeFirstResponder()
        for _ in 0..<50 where engine.isRecording { await wait(0.02) }
        tapMic()
        for _ in 0..<40 where other.text != "別的對話" + head { await wait(0.1) }
        tapMic()
        await finished()
        for _ in 0..<50 where SharedStore.loadHistory().count < 2 { await wait(0.1) }
        check("離開後馬上講下一句，兩句都在，各在各的位置",
              SharedStore.loadHistory().map(\.transcript) == [full, full] && field.text == before + head
              && other.text == "別的對話" + full)

        await talk()
        tapMic()
        other.becomeFirstResponder()
        await finished()
        await wait(0.6)
        check("按了結束才換輸入框，結果只進歷史",
              SharedStore.loadHistory().map(\.transcript) == [full] && field.text == before + head
              && other.text == "別的對話" && shownNotice == "剛才錄的內容在歷史紀錄")

        await talk(llm: "slow")
        tapMic()
        for _ in 0..<60 where field.text != before + full { await wait(0.1) }
        other.becomeFirstResponder()
        await finished()
        await wait(0.6)
        check("整理中換輸入框，整理版只進歷史",
              SharedStore.loadHistory().first?.refined == "整理：\(full)（慢）" && field.text == before + full && other.text == "別的對話")
    }

    private func settingsTests() {
        Shared.defaults.removeObject(forKey: "asrModelMoved")
        Shared.defaults.set(Settings.legacyASRModel, forKey: "asrModel")
        Settings.migrateASRModel()
        note("存過舊預設的人換到新模型", Settings.asrModel == Settings.defaultASRModel)
        Settings.asrModel = Settings.legacyASRModel
        Settings.migrateASRModel()
        note("之後自己改回舊模型會保留", Settings.asrModel == Settings.legacyASRModel)
        Shared.defaults.removeObject(forKey: "asrModelMoved")
        Settings.asrModel = "my-model"
        Settings.migrateASRModel()
        note("自己填的模型不覆蓋", Settings.asrModel == "my-model" && ASRRequest(model: "my-model", context: "前文").input.isEmpty)
        Shared.defaults.removeObject(forKey: "noiseReduction")
        Shared.defaults.removeObject(forKey: "usesFieldContext")
        note("降噪預設關、前文預設開", !Settings.noiseReduction && Settings.usesFieldContext)

        let before = "你昨天說的那件事，我跟陳宥睿約在"
        note("整理版重複前文會擋下", RefineClient.repeatsContext("我跟陳宥睿約在信義區", transcript: "信義區", before: before))
        note("真的又講一次就不擋", !RefineClient.repeatsContext("我跟陳宥睿約在信義區", transcript: "嗯我跟陳宥睿約在信義區", before: before))
        note("一般整理版不誤擋", !RefineClient.repeatsContext("信義區的咖啡店", transcript: "信義區那個咖啡店", before: before))
    }

    /// 降噪開啟後會變多聲道：只能取第一個，不能把別的聲道混進來。
    private func audioTests() {
        guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 5),
              let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: mono, to: target) else { return note("五聲道只取人聲那一軌", false) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, interleaved: false, channelLayout: layout)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800),
              let data = buffer.floatChannelData else { return note("五聲道只取人聲那一軌", false) }
        buffer.frameLength = 4800
        // 第一軌是 300 Hz 正弦波，其他軌是很大的雜訊；每包剛好 30 個週期，接起來應該是平滑的
        for channel in 0..<5 { for i in 0..<4800 {
            data[channel][i] = channel == 0 ? 0.25 * Float(sin(2 * Double.pi * 300 * Double(i) / 48000)) : (i % 2 == 0 ? 0.9 : -0.3)
        } }
        var bytes = Data()
        for _ in 0..<100 {
            guard let first = RecordingEngine.firstChannel(of: buffer),
                  let audio = RecordingEngine.convert(first, with: converter) else { break }
            bytes.append(audio.bytes)
        }
        let samples = bytes.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let peak = samples.map { abs(Int($0)) }.max() ?? 0
        let jump = zip(samples, samples.dropFirst()).map { abs(Int($0) - Int($1)) }.max() ?? 0
        // 10 秒應有 160000 個取樣；轉換器會暫存幾十毫秒，不能更多。相鄰取樣最多差約 965，更大就是接縫斷掉
        let ok = samples.count > 158400 && abs(peak - 8192) < 300 && jump < 1050
        note("五聲道只取人聲那一軌，連續不掉聲音\(ok ? "" : "（\(samples.count) 個取樣，最大 \(peak)，跳動 \(jump)）")", ok)
    }

    private func recognitionTests() async {
        await speak(asr: "tail", llm: nil, ready: { !self.engine.state.partialText.isEmpty }, beforeStop: {
            self.checkEngine("新模型邊講邊出字", self.engine.state.phase == .recording && !self.engine.state.partialText.isEmpty)
        })
        await until { $0.phase == .transcript }

        await speak(asr: "pause", llm: "echo")
        await until { $0.phase == .refined }
        checkEngine("中途停頓，最後一句不會漏", engine.state.refinedText == "整理：第一句，第二句")

        usage.clear()
        await speak(asr: "reject", llm: nil, beforeStop: {
            self.checkEngine("新模型被拒絕時不打斷錄音", self.engine.isRecording && self.engine.state.phase == .recording)
        })
        await until { $0.phase == .transcript || $0.phase == .error }
        checkEngine("新模型被拒絕就退回舊模型，錄音完整",
                    ["退回streaming169600|None|False|", "退回streaming160000|None|False|"].contains(engine.state.transcript)
                    && engine.state.usedFallback)
        let fellBack = usage.report(nil)
        checkUsage("退回舊模型的那次算舊模型的錢，被拒絕的不算",
                   fellBack.lines.map(\.model) == [Settings.legacyASRModel] && fellBack.lines[0].calls == 1
                   && close(fellBack.usd, asrCost), fellBack)

        await speak(asr: "down", llm: nil)
        await until { $0.phase == .transcript || $0.phase == .error }
        checkEngine("新模型連不上也退回，錄音完整", engine.state.transcript == "退回streaming160000|None|False|")

        await speak(asr: "cut", llm: nil, context: InputContext(before: "約在陳宥睿家"), seconds: 3)
        await until { $0.phase == .transcript || $0.phase == .error }
        checkEngine("講到一半斷線，接回來補送並帶同一份前文",
                    ["補送169600", "補送160000"].contains { engine.state.transcript == $0 + "|near_meeting_16k|True|約在陳宥睿家" })
    }

    private func contextTests() async {
        // 走真的路徑：鍵盤寫前文、發通知，主 App 取用後開始錄
        engine.setStandby(true)
        let long = String(repeating: "前", count: 300) + "我跟陳宥睿約在"
        await speakFromKeyboard(long, asr: "params", llm: "context")
        checkEngine("辨識帶最靠近游標的 200 字，用近距離收音",
                    engine.state.transcript == "near_meeting_16k|True|" + String(long.suffix(200)))
        checkEngine("整理也帶同一份前文", engine.state.refinedText == "有前文")

        await speakFromKeyboard(nil, asr: "params", llm: "context")
        checkEngine("下一次不沿用舊前文",
                    engine.state.transcript == "near_meeting_16k|True|" && engine.state.refinedText == "沒有前文")

        await speakFromKeyboard("過期的文字", age: 6, asr: "params", llm: "context")
        checkEngine("過期的前文不採用",
                    engine.state.transcript == "near_meeting_16k|True|" && engine.state.refinedText == "沒有前文")

        Settings.usesFieldContext = false
        await speakFromKeyboard("關掉就不能送", asr: "params", llm: "context")
        checkEngine("關掉開關，辨識和整理都不帶",
                    engine.state.transcript == "near_meeting_16k|True|" && engine.state.refinedText == "沒有前文")
        Settings.usesFieldContext = true

        SharedStore.saveContext(InputContext(before: "別的輸入框的文字"))
        use(asr: "params", llm: "context")
        engine.beginDictation()   // App 內與動作按鈕都走這裡
        await feedAndStop()
        checkEngine("在 App 內錄音不帶前文",
                    engine.state.transcript == "near_meeting_16k|True|" && engine.state.refinedText == "沒有前文")
        SharedStore.clearContext()

        await speakFromKeyboard("我跟陳宥睿約在", asr: "tail", llm: "repeat")
        checkEngine("整理版重複前文就留逐字稿",
                    engine.state.phase == .transcript && engine.state.refinedText.isEmpty
                    && engine.state.transcript == "明天下午三點開會記得帶電腦" && engine.state.errorMessage.contains("前文"))
    }

    // MARK: - 用量與費用

    private let usage = UsageStore.shared
    /// 假伺服器回的累計用量：辨識輸入 60、輸出 12；整理輸入 1000（其中 200 命中快取）、輸出 50。新加坡單價
    private let asrCost = (60 * 0.93 + 12 * 0.70) / 1_000_000
    private let refineCost = (800 * 0.15 + 200 * 0.016 + 50 * 0.47) / 1_000_000

    private func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-12 }
    private func lines(_ kind: UsageStore.Kind, in report: UsageStore.Report) -> [UsageStore.Line] {
        report.lines.filter { $0.kind == kind }
    }
    private func checkUsage(_ name: String, _ ok: Bool, _ report: UsageStore.Report) {
        results.append("\(ok ? "ok  " : "FAIL") \(name)\(ok ? "" : "｜\(report)")")
    }

    private func usageStoreTests() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        let store = UsageStore(file: file), other = UsageStore(file: file)
        let taipei = TimeZone(identifier: "Asia/Taipei")!, utc = TimeZone(identifier: "UTC")!
        func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
        func add(_ date: String) {
            store.add(id: date, kind: .refine, model: Settings.defaultLLMModel, region: .singapore,
                      usage: ModelUsage(input: 1000), at: at(date))
        }
        ["2026-11-30T23:59:00+08:00", "2026-12-01T00:01:00+08:00", "2026-12-25T23:59:00+08:00", "2026-12-26T00:01:00+08:00"].forEach(add)
        let now = at("2026-12-26T12:00:00+08:00")
        func calls(_ component: Calendar.Component?, _ zone: TimeZone) -> Int {
            store.report(component, now: now, timeZone: zone).lines.first?.calls ?? 0
        }
        // 台北 12/1 00:01 是 UTC 的 11/30，12/26 00:01 是 UTC 的 12/25
        let inTaipei: [Int] = [calls(.day, taipei), calls(.month, taipei), calls(nil, taipei)]
        let inUTC: [Int] = [calls(.day, utc), calls(.month, utc), calls(nil, utc)]
        note("跨日跨月照手機時區算", inTaipei == [1, 3, 4] && inUTC == [0, 2, 4])

        store.clear()
        store.add(id: "x", kind: .refine, model: "my-model", region: .singapore, usage: ModelUsage(input: 70, output: 9))
        store.add(id: "y", kind: .asr, model: Settings.defaultASRModel, region: .beijing, usage: ModelUsage(input: 1_000_000))
        let mixed = store.report(.day)
        let unknown = mixed.lines.first { $0.model == "my-model" }
        let unknownCounts: [Int?] = [unknown?.unpriced, unknown?.input, unknown?.output]
        note("不認得的模型沒有單價，但記下用量", unknownCounts == [1, 70, 9] && unknown?.usd == 0)
        note("北京用北京的單價", close(mixed.usd, 0.848))

        store.clear()
        DispatchQueue.concurrentPerform(iterations: 200) { i in
            // 兩條連線各自寫同一個檔案，等於兩個行程同時寫；每筆都寫兩次
            for target in [store, other] {
                target.add(id: "\(i)", kind: .refine, model: Settings.defaultLLMModel, region: .singapore, usage: ModelUsage(input: 10))
            }
        }
        _ = other.report(nil)   // 等另一條也寫完
        let busy = store.report(nil).lines.first
        note("兩邊同時寫，不漏算也不重複算", busy?.calls == 200 && busy?.input == 2000)

        let old = Settings.usdToTWD
        Settings.usdToTWD = 30
        let before = Money.twd(2)
        Settings.usdToTWD = 32.5
        let shown: [String] = [before, Money.twd(2), Money.usd(2), Money.twd(0), Money.twd(0.0001)]
        note("改匯率後台幣跟著換算，美元不變", shown == ["NT$60.00", "NT$65.00", "US$2.0000", "NT$0.00", "不到 NT$0.01"])
        Settings.usdToTWD = old
    }

    private func usageTests() async {
        usage.clear()
        SharedStore.clearHistory()
        Settings.asrModel = Settings.defaultASRModel
        Settings.llmModel = Settings.defaultLLMModel
        Settings.refineEnabled = true
        engine.startSession()
        await feedAndStop()
        let actual = usage.report(.day)
        let asr = lines(.asr, in: actual).first, refine = lines(.refine, in: actual).first
        let counts: [Int] = [actual.lines.count, actual.estimated, actual.sentences]
        let refined: [Int?] = [refine?.input, refine?.cached, refine?.output]
        let priced = close(actual.usd(.refine), refineCost) && close(actual.usd, asrCost + refineCost)
        checkUsage("記下阿里雲回傳的實際用量和費用",
                   counts == [2, 0, 1] && refined == [1000, 200, 50] && priced && abs(actual.seconds - 5) < 0.01, actual)
        let heard: [Int?] = [asr?.input, asr?.output]
        checkUsage("辨識用量是累計，不重複加", heard == [60, 12] && close(actual.usd(.asr), asrCost), actual)

        SharedStore.clearHistory()
        checkUsage("清除歷史不影響費用統計", SharedStore.loadHistory().isEmpty && close(usage.report(nil).usd, actual.usd), usage.report(nil))
        SharedStore.appendHistory(transcript: "一句", refined: "一句")
        usage.clear()
        checkUsage("清除統計不影響歷史", usage.report(nil).lines.isEmpty && usage.firstDate == nil && SharedStore.loadHistory().count == 1,
                   usage.report(nil))

        use(asr: "count", llm: "echo")
        engine.startSession()
        await feedAndStop()
        let guessed = usage.report(nil)
        // 送出 169600 位元組是 5.3 秒，每秒 12.5 個 token，進位成 67
        let guessedInput = lines(.asr, in: guessed).first?.input
        let guessedRefine = lines(.refine, in: guessed).first
        checkUsage("沒回傳用量就估算並標示",
                   guessed.estimated == 2 && guessedInput == 67
                   && (guessedRefine?.input ?? 0) > 200 && (guessedRefine?.output ?? 0) > 0, guessed)

        usage.clear()
        Settings.llmModel = "slow"
        let cancelled = Task { try await RefineClient.refine(transcript: "一二三", context: nil, vocabulary: []) { _ in } }
        await wait(1)
        cancelled.cancel()
        _ = try? await cancelled.value
        let half = usage.report(nil)
        checkUsage("整理到一半取消也記一筆估算", half.lines.first?.calls == 1 && half.estimated == 1, half)

        let saved = (try? Data(contentsOf: UsageStore.defaultFile)) ?? Data()
        checkUsage("統計檔裡沒有說話內容", !saved.isEmpty && saved.range(of: Data("收到169600".utf8)) == nil
                   && saved.range(of: Data("一二三".utf8)) == nil, half)
    }

    private func noiseTests() async {
        opened = []
        Settings.noiseReduction = true
        engine.noiseReductionChanged()
        note("待命中打開降噪會重開收音", opened == [true] && engine.standbyOn && engine.noiseReductionOn)

        noiseFails = true
        opened = []
        engine.setStandby(false)
        engine.setStandby(true)
        note("降噪開不起來就退回一般收音",
             opened == [true, false] && engine.standbyOn && !engine.noiseReductionOn && engine.noiseReductionFailed)
        noiseFails = false

        opened = []
        use(asr: "count", llm: nil)
        engine.beginDictation()
        Settings.noiseReduction = false
        engine.noiseReductionChanged()
        note("錄音中改降噪不打斷", opened.isEmpty && engine.isRecording)
        await feedAndStop()
        checkEngine("講完才套用，錄音完整",
                    opened == [false] && engine.standbyOn && !engine.noiseReductionFailed && engine.state.transcript == "收到169600")
        engine.setStandby(false)
        note("關掉待命後鍵盤知道", !SharedStore.engineAlive)
    }

    // 用到才建立：前半段假扮主 App 時，真的引擎不能也在聽通知
    private lazy var engine = RecordingEngine.shared
    private var realClose: () -> Void = {}
    private var opened: [Bool] = []
    private var noiseFails = false

    private func use(asr: String, llm: String?) {
        Settings.asrModel = Settings.defaultASRModel + "#" + asr
        Settings.refineEnabled = llm != nil
        Settings.llmModel = llm ?? ""
    }

    private func speakFromKeyboard(_ before: String?, age: TimeInterval = 0, asr: String, llm: String?) async {
        use(asr: asr, llm: llm)
        if let before {
            SharedStore.saveContext(InputContext(before: before, savedAt: Date().timeIntervalSince1970 - age))
        }
        DarwinNotify.post(Shared.Notify.startDictation)
        for _ in 0..<20 where !engine.isRecording { await wait(0.1) }
        await feedAndStop()
    }

    private func feedAndStop() async {
        await feed()
        await wait(0.6)
        engine.endDictation()
        await until { $0.phase == .refined || $0.phase == .error
            || ($0.phase == .transcript && (!Settings.refineEnabled || !$0.errorMessage.isEmpty)) }
    }

    /// 從別的執行緒餵聲音，和真的錄音一樣
    private func feed() async {
        await Task.detached {
            for _ in 0..<100 { RecordingEngine.shared.ingest(Data(count: 1600), loudness: 0.5) }
        }.value
    }

    private func speak(asr: String, llm: String?, context: InputContext? = nil, seconds: Double = 0.6,
                       ready: () -> Bool = { true }, beforeStop: () -> Void = {}) async {
        use(asr: asr, llm: llm)
        engine.startSession(context: context)
        await feed()
        await wait(seconds)
        for _ in 0..<50 where !ready() { await wait(0.1) }
        beforeStop()
        engine.endDictation()
    }

    private func until(_ done: (DictationState) -> Bool) async {
        for _ in 0..<400 where !done(engine.state) { await wait(0.1) }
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

    private func note(_ name: String, _ ok: Bool) {
        results.append("\(ok ? "ok  " : "FAIL") \(name)\(ok ? "" : "｜\(opened)")")
    }

    private func check(_ name: String, _ ok: Bool) {
        results.append("\(ok ? "ok  " : "FAIL") \(name)\(ok ? "" : "｜實際：\(field.text ?? "")｜\(String(describing: panel?.screen))｜另一個：\(other.text ?? "")｜\(shownNotice ?? "")")")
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
