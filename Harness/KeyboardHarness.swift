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
        audioTests()
        measureResampling()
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
        Settings.asrModel = Settings.defaultASRModel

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
        for channel in 0..<5 { for i in 0..<4800 { data[channel][i] = channel == 0 ? 0.25 : 0.9 } }
        // 連送 10 包共 1 秒：重新取樣只有開頭會延遲十幾毫秒，不能每包都少一截
        var bytes = Data()
        for _ in 0..<10 {
            guard let first = RecordingEngine.firstChannel(of: buffer),
                  let audio = RecordingEngine.convert(first, with: converter) else { break }
            bytes.append(audio.bytes)
        }
        let samples = bytes.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let middle = samples.isEmpty ? 0 : Int(samples[samples.count / 2])
        let ok = samples.count > 15600 && abs(middle - 8192) < 300
        note("五聲道只取人聲那一軌\(ok ? "" : "（\(samples.count) 個取樣，中間值 \(middle)）")", ok)
    }

    private func measureResampling() {
        let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
        for method in [AVAudioConverterPrimeMethod.normal, .none, .pre] {
            for (rate, size) in [(48000.0, 4800), (48000.0, 4096), (44100.0, 4410), (24000.0, 2400)] {
                let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
                let converter = AVAudioConverter(from: source, to: target)!
                converter.primeMethod = method
                var bytes = Data()
                var t = 0
                for _ in 0..<100 {
                    let b = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(size))!
                    b.frameLength = AVAudioFrameCount(size)
                    for i in 0..<size { b.floatChannelData![0][i] = 0.5 * Float(sin(2 * Double.pi * 300 * Double(t) / rate)); t += 1 }
                    if let a = RecordingEngine.convert(b, with: converter) { bytes.append(a.bytes) }
                }
                let s = bytes.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
                // 300 Hz 正弦波相鄰取樣最多差約 1930；超過就是接縫斷掉
                let jumps = zip(s, s.dropFirst()).filter { abs(Int($0) - Int($1)) > 2100 }.count
                results.append("量測 prime=\(method.rawValue) \(Int(rate))/\(size)：應有 \(Int(Double(t) * 16000 / rate))，實得 \(s.count)，斷點 \(jumps)")
            }
        }
    }

    private func recognitionTests() async {
        await speak(asr: "tail", llm: nil, ready: { !self.engine.state.partialText.isEmpty }) {
            self.checkEngine("新模型邊講邊出字", self.engine.state.phase == .recording && !self.engine.state.partialText.isEmpty)
        }
        await until { $0.phase == .transcript }

        await speak(asr: "pause", llm: "echo")
        await until { $0.phase == .refined }
        checkEngine("中途停頓，最後一句不會漏", engine.state.refinedText == "整理：第一句，第二句")

        await speak(asr: "reject", llm: nil) {
            self.checkEngine("新模型被拒絕時不打斷錄音", self.engine.isRecording && self.engine.state.phase == .recording)
        }
        await until { $0.phase == .transcript || $0.phase == .error }
        checkEngine("新模型被拒絕就退回舊模型，錄音完整",
                    engine.state.transcript == "退回streaming169600|None|False|" && engine.state.usedFallback)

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

    private func note(_ name: String, _ ok: Bool) {
        results.append("\(ok ? "ok  " : "FAIL") \(name)\(ok ? "" : "｜\(opened)")")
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
