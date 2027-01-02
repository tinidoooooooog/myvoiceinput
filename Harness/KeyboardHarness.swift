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

/// 假的輸入框：可以限制鍵盤看得到多少，也可以慢一點才更新，像真的別的 App。
private final class FakeField: NSObject, UITextDocumentProxy {
    enum Kind { case line, window(Int), nothing }
    private var characters: [Character]
    private(set) var cursor: Int
    private let kind: Kind
    private var snapshots: [(at: TimeInterval, before: String, after: String)] = []
    var text: String { String(characters) }

    init(_ text: String, cursor: Int, kind: Kind) {
        characters = Array(text)
        self.cursor = cursor
        self.kind = kind
        super.init()
        snap(at: 0)
    }

    private func snap(at time: TimeInterval = CACurrentMediaTime()) {
        var before = String(characters[..<cursor]), after = String(characters[cursor...])
        switch kind {
        case .line:
            before = before.components(separatedBy: "\n").last ?? ""
            after = after.components(separatedBy: "\n").first ?? ""
        case .window(let size):
            before = String(before.suffix(size))
            after = String(after.prefix(size))
        case .nothing:
            before = ""
            after = ""
        }
        snapshots = snapshots.suffix(3000) + [(time, before, after)]
    }
    private var shown: (at: TimeInterval, before: String, after: String) {
        let now = CACurrentMediaTime()
        return snapshots.last { $0.at <= now - 0.06 } ?? snapshots[0]
    }

    var documentContextBeforeInput: String? { shown.before.isEmpty ? nil : shown.before }
    var documentContextAfterInput: String? { shown.after.isEmpty ? nil : shown.after }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    let documentIdentifier = UUID()
    var hasText: Bool { !characters.isEmpty }

    func insertText(_ text: String) {
        characters.insert(contentsOf: Array(text), at: cursor)
        cursor += text.count
        snap()
    }
    func deleteBackward() {
        guard cursor > 0 else { return }
        cursor -= 1
        characters.remove(at: cursor)
        snap()
    }
    func adjustTextPosition(byCharacterOffset offset: Int) {
        var left = abs(offset)
        while left > 0, offset > 0 ? cursor < characters.count : cursor > 0 {
            left -= String(characters[offset > 0 ? cursor : cursor - 1]).utf16.count
            cursor += offset > 0 ? 1 : -1
        }
        snap()
    }
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
    func unmarkText() {}
}

/// 給 LifecycleUITests 當「別的 App」：兩個輸入框，加上在同一個輸入框換對話，還有一個放長文章的。
final class HostController: UIViewController, UITextViewDelegate {
    private let article = UITextView()
    private let place = UILabel()
    static let long = (1...40).map { "第\($0)段：這是一段比較長的文字，用來確認整篇都讀得到。😀" }.joined(separator: "\n")

    func textViewDidChangeSelection(_ textView: UITextView) {
        place.text = "游標 \(textView.selectedRange.location)／\(textView.text.count) 字，\(textView.text == Self.long ? "和原本一樣" : "不一樣")"
    }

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
        let fill = UIButton(type: .system, primaryAction: UIAction(title: "長文章") { [article] _ in
            article.text = Self.long
            article.becomeFirstResponder()
            article.selectedRange = NSRange(location: 500, length: 0)
        })
        let top = UIButton(type: .system, primaryAction: UIAction(title: "短句") { [article] _ in
            article.text = "早安今天好"
            article.becomeFirstResponder()
            article.selectedRange = NSRange(location: 5, length: 0)
        })
        let buttons = UIStackView(arrangedSubviews: [next, done, fill, top])
        buttons.distribution = .fillEqually
        article.accessibilityIdentifier = "C"
        article.font = .preferredFont(forTextStyle: .body)
        article.backgroundColor = .secondarySystemBackground
        article.delegate = self
        article.frame = CGRect(x: 16, y: 290, width: 340, height: 120)
        view.addSubview(article)
        place.accessibilityIdentifier = "place"
        place.font = .preferredFont(forTextStyle: .footnote)
        let stack = UIStackView(arrangedSubviews: fields + [buttons, place])
        stack.axis = .vertical
        stack.spacing = 12
        stack.frame = CGRect(x: 16, y: 80, width: 340, height: 200)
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
    private let raw = "嗯那個週六十點，不對，十一點碰面"
    private let refined = "週六11點碰面"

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
        check("寫好後復原鍵亮起", panel?.canUndo == true && panel?.canPutBack == false)
        press("復原")
        await wait(0.4)
        check("復原拿掉整句，可以放回逐字稿", field.text == before && panel?.canPutBack == true)
        panel?.onPutBack?()
        await wait(0.4)
        check("放回逐字稿", field.text == before + raw && panel?.canPutBack == false)
        press("復原")
        await wait(0.4)
        check("放回的也能復原", field.text == before && panel?.canPutBack == false)

        Settings.usesFieldContext = false
        await dictate()
        check("關掉前文開關，鍵盤就不寫", Shared.defaults.data(forKey: Shared.Key.inputContext) == nil)
        Settings.usesFieldContext = true
        press("，")
        send { $0.phase = .refined; $0.refinedText = self.refined }
        await wait(0.9)
        check("整理中打了字，不刪使用者的字", field.text == before + raw + "，")

        await dictate()
        field.selectedRange = NSRange(location: 1, length: 0)
        send { $0.phase = .refined; $0.refinedText = self.refined }
        await wait(0.9)
        check("整理中移動游標，不刪使用者的字", field.text == before + raw)

        await dictate()
        send { $0.phase = .transcript; $0.errorMessage = "整理失敗" }
        await wait(0.6)
        check("整理失敗留逐字稿", field.text == before + raw && talkKey?.mode == .idle)

        await start(speaks: false)
        send { $0.phase = .error; $0.errorMessage = "沒聽到內容，再說一次" }
        await wait(0.6)
        check("沒聽到時不動文字", field.text == before && talkKey?.mode == .idle)
        tapMic()
        await wait(0.3)
        check("出錯後點一次就能重錄", talkKey?.mode == .recording)
        tapMic()
        await wait(0.3)
        let waited = talkKey?.mode == .processing
        for _ in 0..<6 { SharedStore.beat(); await wait(1) }
        check("主 App 沒回應時不會卡住", waited && talkKey?.mode == .idle && field.text == before)

        await keyboardFollowUps()
        await transitionTests()
        await deleteTests()
        await undoTests()
        await strictFieldTests()
        if CommandLine.arguments.contains("-quick") {
            quickSetup()
            await vocabularyTests()
            await listeningTests()
            await quickDirectTests()
        } else {
            await engineTests()
            await listeningTests()
            await leavingTests()
            await directTests()
        }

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
        send { $0.transcript = self.raw + "記得帶水" }
        await wait(0.6)
        check("正式結果晚到，補上句尾", field.text == before + raw + "記得帶水")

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

    // MARK: - 轉場

    private func transitionTests() async {
        await wait(1)
        SharedStore.beat()
        var startedAt: TimeInterval = 0
        let token = DarwinNotify.observe(Shared.Notify.startDictation) { startedAt = CACurrentMediaTime() }
        _ = token
        await wait(0.3)
        let tapped = CACurrentMediaTime()
        tapMic()
        let took = CACurrentMediaTime() - tapped
        for _ in 0..<50 where startedAt == 0 { await wait(0.005) }
        let moving = talkKey?.isInkMoving == true
        note("按下馬上通知開始收音，不等動畫（按下的處理 \(Int(took * 1000)) 毫秒，通知在 \(Int((startedAt - tapped) * 1000)) 毫秒送到，黑色還在長 \(moving)）",
             startedAt > 0 && startedAt - tapped < 0.15 && moving)
        tapMic()
        check("黑色還在長時再點一下，馬上結束", talkKey?.mode == .processing)
        state = DictationState()
        state.sessionID = UUID().uuidString
        send { $0.phase = .error; $0.errorMessage = "沒聽到內容，再說一次" }
        for _ in 0..<40 where talkKey?.mode != .idle { await wait(0.01) }
        let shrinking = talkKey?.isInkMoving == true
        tapMic()
        check("黑色還在縮時再點一下，馬上開始", shrinking && talkKey?.mode == .recording)
        for _ in 0..<7 { tapMic() }   // 連點：開始、結束交錯，最後停在哪都不能亂
        await wait(1)
        let covered = talkKey?.mode != .idle
        let talking = talkKey?.mode == .recording
        check("亂點之後畫面和狀態一致", showsKeys == (talking || !covered) && (!showsKeys || key("逗號")?.isOnInk == talking) && talkKey?.isInkMoving == false)
        if talkKey?.mode == .recording { tapMic() }
        send { $0.sessionID = UUID().uuidString; $0.phase = .error; $0.errorMessage = "結束" }
        await wait(1)
        check("結束後按鍵都回來", talkKey?.mode == .idle && showsKeys && key("逗號")?.isOnInk == false)

        guard let panel else { return check("鍵盤畫面", false) }
        let names = ["復原", "逗號", "句號", "問號", "換行", "刪除"]
        let places = { names.map { self.key($0).map { panel.convert($0.bounds, from: $0) } ?? .zero } }
        let idle = places()
        SharedStore.beat()
        tapMic()
        // 黑色還在長的時候就一直點得到，不會消失再出現
        var steady = true
        for _ in 0..<20 {
            steady = steady && showsKeys && places() == idle && panel.hitTest(CGPoint(x: idle[5].midX, y: idle[5].midY), with: nil) === key("刪除")
            await wait(0.02)
        }
        note("聆聽時按鍵和待機同位置、同大小，轉場中一直在", steady && key("刪除")?.isOnInk == true)
        // 下排整條逐點看：不是按鍵就是空的，沒有一點算講完；上面整塊都是講完
        let top = idle[0].minY - 8, bottom = panel.bounds.height
        var wrong = 0, above = 0
        for x in stride(from: 1.0, to: panel.bounds.width, by: 3) {
            for y in stride(from: top + 0.5, to: bottom, by: 3) where panel.hitTest(CGPoint(x: x, y: y), with: nil) is TalkView { wrong += 1 }
        }
        for x in stride(from: 12.0, to: panel.bounds.width - 12, by: 12) {
            for y in stride(from: 12.0, to: top - 1, by: 12) where !(panel.hitTest(CGPoint(x: x, y: y), with: nil) is TalkView) { above += 1 }
        }
        note("聆聽時按鍵列和縫隙點不到講完，上面的黑色都是講完（\(wrong)、\(above)）", wrong == 0 && above == 0)
        note("聆聽時復原不能按，換行可以", key("復原")?.isEnabled == false && key("換行")?.isEnabled == true)
        panel.returnSends = true
        let blocked = key("換行")?.isEnabled == false
        panel.returnSends = false
        note("聆聽時會送出的鍵不能按", blocked)
        tapMic()
        await wait(0.4)
        check("整理中按鍵收起來，點哪裡都是說下一句", !showsKeys && panel.hitTest(CGPoint(x: idle[5].midX, y: idle[5].midY), with: nil) is TalkView)
        send { $0.sessionID = UUID().uuidString; $0.phase = .error; $0.errorMessage = "結束" }
        await wait(1)
        check("結束後點得到按鍵", panel.hitTest(CGPoint(x: idle[5].midX, y: idle[5].midY), with: nil) is KeyButton && places() == idle)

        for width in [320.0, 375, 393] {
            for globe in [false, true] {
                let sample = KeyboardPanelView()
                sample.showsGlobe = globe
                sample.frame = CGRect(x: 0, y: 0, width: width, height: KeyboardPanelView.regularHeight)
                sample.layoutIfNeeded()
                let all = sample.subviews.flatMap(\.subviews).compactMap { $0 as? KeyButton }.filter { !$0.isHidden }
                let small = all.filter { key in
                    // 實際點得到的寬高，包含按鍵之間的空隙
                    let y = key.bounds.midY, x = key.bounds.midX
                    let across = stride(from: -10.0, to: key.bounds.width + 10, by: 0.5).filter { key.point(inside: CGPoint(x: $0, y: y), with: nil) }
                    let down = stride(from: -10.0, to: key.bounds.height + 10, by: 0.5).filter { key.point(inside: CGPoint(x: x, y: $0), with: nil) }
                    return Double(across.count) / 2 < 44 || Double(down.count) / 2 < 44
                }
                note("寬 \(Int(width))\(globe ? "、有地球鍵" : "")：\(all.count) 顆按鍵都有 44 點，也都有名稱",
                     all.count == (globe ? 7 : 6) && small.isEmpty && all.allSatisfy { !($0.accessibilityLabel ?? "").isEmpty })
            }
        }
    }

    // MARK: - 刪除與復原：真的輸入框

    private func fill(_ text: String, cursor: Int? = nil) async {
        field.becomeFirstResponder()
        field.text = text
        field.selectedRange = NSRange(location: cursor ?? (text as NSString).length, length: 0)
        await wait(1.2)   // 上一輪的復原紀錄對不上，會自己清掉
        if panel?.canUndo == true { check("換了內容，復原鍵要變灰", false) }
    }

    private func tapDelete(_ times: Int, gap: Double = 0.1) async {
        for i in 0..<times {
            if i > 0 { await wait(gap) }
            press("刪除")
        }
    }

    /// 和手指按住一樣，用按鍵自己的計時。done 成立就放開，回傳按了幾秒。
    @discardableResult
    private func holdDelete(atMost limit: Double, until done: () -> Bool = { false }) async -> Double {
        guard let key = key("刪除") else { return 0 }
        let start = Date()
        _ = key.beginTracking(UITouch(), with: nil)
        while !done(), -start.timeIntervalSinceNow < limit { await wait(0.02) }
        let took = -start.timeIntervalSinceNow
        key.endTracking(nil, with: nil)
        return took
    }

    private func deleteTests() async {
        let text = "早安，今天👨‍👩‍👧好"
        await fill(text)
        await tapDelete(1)
        await wait(0.6)
        check("點一下刪一個字", field.text == "早安，今天👨‍👩‍👧")
        press("復原")
        await wait(0.3)
        check("刪字可以復原", field.text == text && panel?.canUndo == false)

        for times in [2, 3, 5] {
            await tapDelete(times, gap: 0.04)
            await wait(0.05)   // 輸入框自己更新要一點時間
            let soon = field.text
            await wait(1)
            check("快點 \(times) 下，馬上剛好刪 \(times) 個字", soon == String(text.dropLast(times)) && field.text == soon)
            press("復原")
            await wait(0.4)
            check("快點 \(times) 下，一次復原", field.text == text && panel?.canUndo == false)
        }

        await tapDelete(2, gap: 0.5)
        await wait(0.8)
        check("慢慢點兩下只刪兩個字", field.text == "早安，今天")
        press("復原")
        press("復原")
        await wait(0.5)
        check("連按兩次復原，退回兩步", field.text == text)

        await holdDelete(atMost: 5) { self.field.text == "" }
        await wait(1.5)
        check("按住清空短訊息", field.text == "" && panel?.canUndo == true)
        press("復原")
        await wait(0.4)
        check("短訊息一次復原", field.text == text && panel?.canUndo == false)

        let message = "明天下午三點開會，記得帶筆電跟上次的資料。如果來不及的話，先跟小王說一聲，他會幫你留位子。\n另外停車場在整修，要停隔壁那棟😀，走過來大概五分鐘，早一點出門比較保險，謝謝大家，到時候見，有問題再打給我。"
        await fill(message)
        let took = await holdDelete(atMost: 10) { self.field.text == "" }
        await wait(1)
        let cleared = field.text == ""
        press("復原")
        await wait(0.5)
        check("按住清空 \(message.count) 字（\(String(format: "%.1f", took)) 秒），復原後一字不差", cleared && field.text == message && took < 4)

        let long = (1...20).map { "第\($0)段：這是一段比較長的文字，用來確認整篇都讀得到、刪得掉，也放得回來。😀\n" }.joined() + "\n\n結尾"
        for cursor in [(long as NSString).length, 700] {
            let tail = (long as NSString).substring(from: cursor), head = (long as NSString).substring(to: cursor)
            await fill(long, cursor: cursor)
            await holdDelete(atMost: 1.8)
            let stopped = field.text ?? ""
            await wait(1)
            let left = String(stopped.dropLast(tail.count))
            check("按到一半放開（剩 \(left.count) 字），馬上停、後面不動",
                  field.text == stopped && stopped.hasSuffix(tail) && head.hasPrefix(left) && left.count < head.count - 8)
            press("復原")
            await wait(0.6)
            check("按到一半的，一次復原、游標回到原位", field.text == long && field.selectedRange.location == cursor)

            let took = await holdDelete(atMost: 60) { self.field.text == tail }
            await wait(1.5)
            let only = field.text == tail
            press("復原")
            await wait(0.6)
            check("按住刪完前面 \(head.count) 字（\(String(format: "%.1f", took)) 秒），後面不動，復原後一字不差、游標回到原位",
                  only && field.text == long && field.selectedRange.location == cursor)
        }
        for (name, article, cursor) in [("開頭是空行", "\n第一行有字。\n第二行也有", 13), ("游標在句子中間", "第一句話。第二句，還有。\n\n第三句話說到一半。後面", 18)] {
            await fill(article, cursor: cursor)
            let tail = (article as NSString).substring(from: cursor)
            await holdDelete(atMost: 8) { self.field.text == tail }
            await wait(1.5)
            let left = field.text ?? ""
            press("復原")
            await wait(0.6)
            check("\(name)，按住刪完再復原（剩 \(left.debugDescription)）", left == tail && field.text == article && field.selectedRange.location == cursor)
        }
        await fill(long, cursor: 0)
        await holdDelete(atMost: 1.5)
        await wait(0.5)
        check("游標在最前面，按住什麼都不動", field.text == long && field.selectedRange.location == 0)
    }

    private func undoTests() async {
        await fill("好")
        press("，")
        await wait(0.1)
        press("。")
        await wait(0.1)
        press("。")
        check("句尾已有標點就換掉，同一個不重複", field.text == "好。")
        press("復原")
        await wait(0.2)
        let once = field.text
        press("復原")
        await wait(0.4)
        check("標點一步步復原", once == "好，" && field.text == "好" && panel?.canUndo == false)

        press("換行")
        await wait(0.6)
        press("？")
        await wait(0.6)
        let typed = field.text
        press("復原")
        press("復原")
        await wait(0.5)
        check("換行可以復原", typed == "好\n？" && field.text == "好")

        await fill("把這幾個字換掉")
        field.selectedRange = NSRange(location: 1, length: 4)
        press("刪除")
        await wait(0.4)
        let cut = field.text
        press("復原")
        await wait(0.4)
        check("選取一段刪除，復原後放回", cut == "把換掉" && field.text == "把這幾個字換掉")

        await dictate()
        send { $0.phase = .refined; $0.refinedText = self.refined }
        await wait(1)
        press("，")
        await wait(0.6)
        await tapDelete(1)
        await wait(0.6)
        await holdDelete(atMost: 20) { self.field.text == "" }
        await wait(1)
        var seen: [String] = []
        for _ in 0..<4 {
            press("復原")
            await wait(0.4)
            seen.append(field.text)
        }
        check("一路復原：按住清空、刪字、標點、整句｜\(seen)", seen == [before + refined, before + refined + "，", before + refined, before])

        await fill("你好")
        press("，")
        await wait(0.5)
        other.text = "別的對話，"
        other.becomeFirstResponder()
        other.selectedRange = NSRange(location: 5, length: 0)
        press("復原")   // 剛換過去就按
        await wait(1.5)
        check("換了輸入框就不能復原，兩邊的字都不動",
              field.text == "你好，" && other.text == "別的對話，" && panel?.canUndo == false)

        await fill("你好")
        press("，")
        await wait(0.5)
        field.text = "別人的字"
        press("復原")
        await wait(1.5)
        check("同一個輸入框換了內容就不能復原", field.text == "別人的字" && panel?.canUndo == false)

        await fill("前面的字後面的字")
        press("，")
        await wait(0.5)
        field.selectedRange = NSRange(location: 3, length: 0)
        press("復原")
        await wait(1)
        check("游標移走就不能復原", field.text == "前面的字後面的字，" && panel?.canUndo == false)

        await fill("清空之後")
        await holdDelete(atMost: 5) { self.field.text == "" }
        await wait(1.8)
        let could = panel?.canUndo == true
        other.text = ""
        other.becomeFirstResponder()
        await wait(1.5)
        press("復原")
        await wait(0.5)
        check("清空後換到另一個空的輸入框，不會把字寫過去", could && other.text == "" && field.text == "" && panel?.canUndo == false)
        other.text = "別的對話"
        await fill(before)
    }

    /// 別的 App 給鍵盤的資訊比較少，也比較慢：用假的輸入框模擬。
    private func strictFieldTests() async {
        let varied = (1...12).map { "第\($0)句有一點長😀，" }.joined()
        for (name, kind) in [("只看得到這一行", FakeField.Kind.line), ("只看得到前後 60 個字", .window(60))] {
            for (what, middle) in [("一般文章", varied), ("一長串一樣的字", String(repeating: "哈", count: 300))] {
                let text = "第一段有一些字，後面還有。\n\n第三段👍🏽在這裡\n" + middle + "\n最後一段"
                for (cursor, seconds) in [(text.count, 40.0), (20, 40), (text.count, 1.6)] {
                    let fake = FakeField(text, cursor: cursor, kind: kind)
                    let id = UUID()
                    let editor = FieldEditor(field: { fake }, documentID: { id })
                    let tail = String(text.dropFirst(cursor)), start = Date()
                    var changed = start, last = fake.text
                    editor.delete(continuing: false)
                    await wait(0.42)
                    while -start.timeIntervalSinceNow < seconds, -changed.timeIntervalSinceNow < 3, fake.text != tail {
                        editor.hold(fast: -start.timeIntervalSinceNow >= 1)
                        await wait(0.07)
                        if fake.text != last { (last, changed) = (fake.text, Date()) }
                    }
                    let took = -start.timeIntervalSinceNow
                    await wait(1)
                    let left = fake.text
                    editor.undo()
                    await wait(1)
                    // 一長串一樣的字分不出刪到第幾個，可以提早停，但不能少字
                    let done = seconds < 10 || left == tail || middle != varied
                    let ok = done && left.hasSuffix(tail) && left.count < text.count - 8 && fake.text == text && fake.cursor == cursor
                    results.append("\(ok ? "ok  " : "FAIL") 按住刪再復原，\(name)、\(what)、每次慢 60 毫秒、游標在 \(cursor)、\(String(format: "%.1f", took)) 秒、剩 \(left.count - tail.count) 字"
                        + (ok ? "" : "｜剩 \(left.debugDescription)｜復原後 \(fake.text.debugDescription)｜游標 \(fake.cursor)"))
                }
            }
        }

        let hidden = FakeField("讀不到的內容", cursor: 6, kind: .nothing)
        let editor = FieldEditor(field: { hidden }, documentID: { nil })
        editor.delete(continuing: false)
        for _ in 0..<20 { editor.hold(fast: true); await wait(0.03) }
        note("完全讀不到文字的 App：按住只刪第一下那個字", hidden.text == "讀不到的內" && !editor.canUndo)

        let quick = FakeField("一二三四五六七八九十", cursor: 10, kind: .window(60))
        let fast = FieldEditor(field: { quick }, documentID: { nil })
        for i in 0..<4 { fast.delete(continuing: i > 0) }   // 系統還沒更新就一直刪
        fast.type("，")
        fast.type("。")
        let typed = quick.text
        fast.undo(); fast.undo(); fast.undo()
        await wait(1.2)
        note("系統更新得慢時快速按，記錄也不會亂（\(typed)→\(quick.text)）", typed == "一二三四五六。" && quick.text == "一二三四五六七八九十")
    }

    // MARK: - 快速檢查用：只看按下到收音，以及一句話的流程

    private func quickSetup() {
        realClose = engine.closeMicrophone
        engine.openMicrophone = { _ in nil }
        engine.closeMicrophone = {}
        Settings.testServer = "127.0.0.1:8765"
        Settings.asrKey = "test-key"
        SharedStore.clearHistory()
        SharedStore.stopBeat()
    }

    private func quickDirectTests() async {
        engine = .keyboard
        defer { engine = .shared }
        await reopen()
        await directStartTest()
        await talk(llm: "echo")
        tapMic()
        await finished()
        check("鍵盤直接錄音，整理版換上", field.text == before + "整理：" + full)
        press("復原")
        await wait(0.4)
        check("鍵盤直接錄音，復原拿掉整句", field.text == before)
        await listeningEdits()
    }

    /// 按下到真的開始收音要多久；動畫同時在跑。
    private func directStartTest() async {
        resetForTalk(asr: "tail", llm: nil)
        var times: [Int] = [], alone: [Int] = []
        for _ in 0..<5 {
            // 同一顆麥克風，沒有動畫、不經過鍵盤要多久，拿來比
            await wait(1.2)
            var open = false
            let plain = CACurrentMediaTime()
            microphone.open(in: field.keyboard.view, noiseReduction: Settings.noiseReduction) { _ in open = true }
            while !open, CACurrentMediaTime() - plain < 5 { await wait(0.005) }
            alone.append(Int((CACurrentMediaTime() - plain) * 1000))
            await wait(0.3)
            microphone.close()
            await wait(1.2)
            let start = CACurrentMediaTime()
            tapMic()
            while !engine.isRecording, CACurrentMediaTime() - start < 5 { await wait(0.005) }
            times.append(Int((CACurrentMediaTime() - start) * 1000))
            await wait(0.3)
            tapMic()
            await finished()
            _ = SharedStore.takeNotice()
        }
        let slower = times.sorted()[2] - alone.sorted()[2]
        note("按下到開始收音：有動畫 \(times) 毫秒，只開麥克風 \(alone) 毫秒，中位數差 \(slower)", slower < 400)
        SharedStore.clearHistory()
        field.text = before
        await wait(1.2)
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
        await vocabularyTests()
        await noiseTests()
        await usageTests()
        Settings.asrModel = Settings.defaultASRModel

        await speak(asr: "tail", llm: "echo")
        await until { $0.phase == .refined }
        checkEngine("按結束後才到的正式結果有收到", engine.state.refinedText == "整理：週五傍晚六點去接小孩再買牛奶")

        await speak(asr: "nofinal", llm: "echo")
        await until { $0.phase == .refined }
        checkEngine("一直等不到正式結果就重送，補齊句尾", engine.state.refinedText == "整理：週五傍晚六點去接小孩再買牛奶")

        await speak(asr: "nofinal", llm: nil)
        await until { $0.phase == .transcript || $0.phase == .error }
        checkEngine("沒開整理時也會補齊句尾", engine.state.transcript == "週五傍晚六點去接小孩再買牛奶")

        await longResendTest()

        await speak(asr: "tail", llm: "length")
        await until { $0.phase == .transcript && !$0.errorMessage.isEmpty }
        checkEngine("整理被截斷時保留完整逐字稿",
                    engine.state.transcript == "週五傍晚六點去接小孩再買牛奶" && engine.state.refinedText.isEmpty)

        usage.clear()
        await speak(asr: "drop", llm: "echo")
        await until { $0.phase == .refined }
        checkEngine("斷線後用錄音重送", engine.state.refinedText == "整理：重送成功")
        let resent = usage.report(nil)
        checkUsage("斷線重送：兩次辨識都記，句子只算一句",
                   lines(.asr, in: resent).first?.calls == 2 && resent.sentences == 1, resent)

        await speak(asr: "late", llm: "echo")
        await until { $0.phase == .refined || $0.phase == .error }
        checkEngine("連線很慢時繼續等，不丟掉整句", engine.state.refinedText == "整理：週五傍晚六點去接小孩再買牛奶")

        await speak(asr: "hang", llm: "echo")
        await until { $0.phase == .refined || $0.phase == .error }
        checkEngine("連線卡住時用錄音重送", engine.state.refinedText == "整理：重送成功")

        await speak(asr: "tail", llm: "slow")
        await until { $0.phase == .refining && $0.transcript.hasSuffix("牛奶") }
        let first = engine.state.sessionID
        await speak(asr: "nofinal", llm: "echo")
        await until { $0.phase == .refined }
        await wait(2)
        checkEngine("連講兩句，兩句都進歷史",
                    SharedStore.loadHistory().contains { $0.refined == "整理：週五傍晚六點去接小孩再買牛奶（慢）" }
                    && SharedStore.lateRefined.contains([first, "整理：週五傍晚六點去接小孩再買牛奶（慢）"]))
    }

    /// 整段補送：要等多久、記幾次用量、記憶體會不會多一份。
    private func longResendTest() async {
        usage.clear()
        use(asr: "nofinal", llm: nil)
        engine.startSession()
        await Task.detached {
            for _ in 0..<1200 { RecordingEngine.shared.ingest(Data(count: 1600), loudness: 0.5) }
        }.value
        await wait(3)
        let before = Memory.usedMB
        var peak = before
        let start = Date()
        engine.endDictation()
        while engine.state.phase == .finalizing, -start.timeIntervalSinceNow < 60 {
            peak = max(peak, Memory.usedMB)
            await wait(0.05)
        }
        let sent = usage.report(nil)
        checkEngine("一分鐘的錄音等不到正式結果，補送後完整（按結束後 \(String(format: "%.1f", -start.timeIntervalSinceNow)) 秒，記憶體 \(before)→\(peak) MB）",
                    engine.state.transcript == full && peak - before < 6)
        checkUsage("補送只多記一次", lines(.asr, in: sent).first?.calls == 2 && sent.sentences == 1, sent)

        await speak(asr: "mute", llm: nil)
        let silent = Date()
        await until { $0.phase == .transcript || $0.phase == .error }
        checkEngine("伺服器一直沒回應：重送一次再換舊模型，共等 \(String(format: "%.0f", -silent.timeIntervalSinceNow)) 秒",
                    engine.state.transcript.hasPrefix("退回streaming"))
    }

    // MARK: - 聆聽中手動改字、停頓不加標點：真的鍵盤、輸入框和引擎，伺服器照稿講

    /// 稿子的寫法見 mock-server.py 的 script()
    private func say(_ script: String, llm: String? = nil, after text: String? = nil, until shown: String) async {
        resetForTalk(asr: "say:\(UUID().uuidString.prefix(8)):" + script, llm: llm)
        field.text = text ?? before
        field.becomeFirstResponder()
        await wait(1.3)
        tapMic()
        await see(shown)
    }

    /// 等輸入框變成這樣，最多 6 秒
    private func see(_ text: String) async {
        for _ in 0..<120 where field.text != text { await wait(0.05) }
    }

    private func stopTalking() async {
        tapMic()
        await finished()
    }

    private func listeningTests() async {
        engine.setStandby(true)
        let mic = Task.detached {
            while !Task.isCancelled {
                RecordingEngine.shared.ingest(Data(count: 1600), loudness: 0.5)
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { mic.cancel() }
        await wait(1)
        await pauseTests()
        await listeningEdits()
        engine.setStandby(false)
        field.text = before
        await wait(1)
    }

    private func pauseTests() async {
        let once = "我在想。@0.5|我在想。$@1|要不要去@3"
        await say(once, until: before + "我在想")
        await wait(1)
        let thinking = field.text
        await see(before + "我在想要不要去")
        let on = field.text
        await stopTalking()
        check("停頓一次：想的時候沒有標點，接著講就直接接下去（\(thinking ?? "")→\(on ?? "")）",
              thinking == before + "我在想" && on == before + "我在想要不要去" && field.text == on && SharedStore.loadHistory().first?.transcript == "我在想要不要去")

        await say("我在想。$@0.5|要不要去日本，$@1|今天很熱。我想吃冰。$@1.5|=然後回家。", until: before + "我在想要不要去日本今天很熱。我想吃冰")
        await stopTalking()
        check("停頓多次：接縫沒有標點、伺服器加的逗號也拿掉、句子中間的不動", field.text == before + "我在想要不要去日本今天很熱。我想吃冰然後回家")

        await say("我在想。$@0.5|你要去嗎？$@1|我要。$@1.5", until: before + "我在想你要去嗎？我要")
        await stopTalking()
        check("問句後接著講，問號留著", field.text == before + "我在想你要去嗎？我要")

        await say("我要買 iPhone。$@0.5|iPad，$@1|給媽媽。$@1.5", until: before + "我要買 iPhone iPad給媽媽")
        await stopTalking()
        check("停頓兩邊都是英文空一格，中英交界不補", field.text == before + "我要買 iPhone iPad給媽媽")

        await say("我在想。$@0.5|要不要去，$@1", llm: "echo", until: before + "我在想要不要去")
        await stopTalking()
        check("交給整理的沒有停頓的標點", field.text == before + "整理：我在想要不要去")

        await say("我在想。$@0.5|要不要去，$@1", llm: "length", until: before + "我在想要不要去")
        await stopTalking()
        check("整理失敗，留下的也沒有停頓的標點", field.text == before + "我在想要不要去" && engine.state.refinedText.isEmpty)

        await say("我在想。$@0.5|=!/我在想，$@0.1|要不要去。$@0.2", until: before + "我在想")
        await stopTalking()
        check("斷線整段重送，也沒有停頓的標點", field.text == before + "我在想要不要去")

        await say("我在想@0.5|=我在想。/要不要。$@0.5|去@1.5|=去。", llm: "strip", until: before + "我在想")
        press("，")
        await see(before + "我在想，要不要去")
        let typed = field.text
        await stopTalking()
        check("自己按的逗號留著，後面的停頓不補（\(typed ?? "")）", typed == before + "我在想，要不要去" && field.text == typed)
    }

    private func listeningEdits() async {
        let way = direct ? "直接錄音" : "待命"
        await say("週六十點@0.5|週六十點半去@2.5|週六十點半去接小孩@3/九點@0.5|九點去@1|=九點去接小孩。", until: before + "週六十點")
        await tapDelete(2)
        await wait(0.2)
        let cut = field.text
        await see(before + "週六九點去")
        let more = field.text, on = engine.isRecording
        await wait(1)
        let still = field.text
        await stopTalking()
        check("\(way)：聆聽中刪字，辨識更新和定稿都不會讓它回來（\(cut ?? "")→\(more ?? "")）",
              cut == before + "週六" && more == before + "週六九點去" && still == more && on
              && field.text == before + "週六九點去接小孩" && SharedStore.loadHistory().map(\.transcript) == ["週六九點去接小孩"])
        await wait(1)
        press("復原")
        await wait(0.5)
        check("\(way)：講完按一次復原，回到講話前", field.text == before)

        await say("嗯週六十點@0.5/九點@0.5|=九點碰面", llm: "echo", until: before + "嗯週六十點")
        await tapDelete(2)
        await see(before + "嗯週六九點")
        await stopTalking()
        check("\(way)：AI 整理拿到的是改過的字", field.text == before + "整理：嗯週六九點碰面")

        await say("今天天氣@0.5|=今天天氣很好。/我們@0.7|=我們出去", llm: "strip", until: before + "今天天氣")
        press("，")
        await wait(0.1)
        let marked = field.text
        await see(before + "今天天氣很好，我們")
        let late = field.text
        await stopTalking()
        check("\(way)：聆聽中加標點，晚到的字補在前面，整理也洗不掉（\(marked ?? "")→\(late ?? "")）",
              marked == before + "今天天氣，" && late == before + "今天天氣很好，我們" && field.text == before + "今天天氣很好，我們出去")

        await say("第一行@0.5|=第一行。/第二@0.5|=第二行", llm: "strip", until: before + "第一行")
        press("換行")
        await see(before + "第一行\n第二")
        let line = field.text, typing = engine.isRecording
        await stopTalking()
        check("\(way)：聆聽中換行，繼續聽", line == before + "第一行\n第二" && typing && field.text == before + "第一行\n第二行")

        await say("一二三四五@0.5|一二三四五六七八九十@1|一二三四五六七八九十甲乙@1.5|一二三四五六七八九十甲乙丙丁@2/新@0.5|新的話@1", until: before + "一二三四五")
        await holdDelete(atMost: 5) { self.field.text == self.before }
        let empty = field.text
        await see(before + "新的話")
        let fresh = field.text, recording = engine.isRecording
        await stopTalking()
        check("\(way)：按住刪除時文字還在進來，放開後只接新講的（\(empty ?? "")→\(fresh ?? "")）",
              empty == before && fresh == before + "新的話" && recording && field.text == before + "新的話")

        await say("欸欸@0.5/晚安@1.5", after: "早安今天好", until: "早安今天好欸欸")
        await tapDelete(4)
        await wait(0.3)
        let less = field.text
        await see("早安今晚安")
        await stopTalking()
        let joined = field.text
        await wait(1)
        press("復原")
        await wait(0.5)
        check("\(way)：刪到講話前就有的字，接在游標後面；復原一次全部回來（\(less ?? "")→\(joined ?? "")）",
              less == "早安今" && joined == "早安今晚安" && field.text == "早安今天好")

        await say("週六十點@0.5/九點@0.5|!@1/九點整@0.5|=九點整見", until: before + "週六十點")
        await tapDelete(2)
        await see(before + "週六九點整")
        await stopTalking()
        check("\(way)：刪字後斷線，重連補送只有新講的", field.text == before + "週六九點整見")

        await say("週六十點@0.5/九點@0.5|=!/=九點見", until: before + "週六十點")
        await tapDelete(2)
        await see(before + "週六九點")
        await stopTalking()
        check("\(way)：刪字後整段重新辨識，刪掉的也不會回來", field.text == before + "週六九點見")

        await say("週六十點@0.5/九點@0.5", llm: "length", until: before + "週六十點")
        await tapDelete(2)
        await see(before + "週六九點")
        await stopTalking()
        check("\(way)：刪字後整理失敗，留下改過的字", field.text == before + "週六九點" && engine.state.refinedText.isEmpty)

        await say("一句話@0.5", until: before + "一句話")
        await holdDelete(atMost: 5) { self.field.text == self.before }
        other.becomeFirstResponder()
        for _ in 0..<50 where engine.isRecording { await wait(0.02) }
        let stopped = !engine.isRecording
        await wait(2)
        check("\(way)：改過字之後換輸入框照樣停，不寫到別的地方", stopped && field.text == before && other.text == "別的對話")
        field.becomeFirstResponder()
        _ = SharedStore.takeNotice()
        await wait(1)
    }

    // MARK: - 離開就停：真的鍵盤＋真的引擎，麥克風一直有聲音進來

    private let head = "週五傍晚六點"
    private let full = "週五傍晚六點去接小孩再買牛奶"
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
              !text.isEmpty, text != "已自動結束" else { return nil }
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
              panel?.screen == .idle("") && microphone.webView != nil && !microphone.isCapturing)

        await directStartTest()
        usage.clear()
        await talk()
        check("鍵盤直接錄音，邊講邊出字；主 App 沒有動",
              field.text == before + head && microphone.isCapturing && talkKey?.mode == .recording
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
        press("復原")
        await wait(0.4)
        let removed = field.text == before
        panel?.onPutBack?()
        await wait(0.4)
        check("鍵盤直接錄音，復原後放回逐字稿", removed && field.text == before + full)

        resetForTalk(asr: "params", llm: "context")
        await wait(1.5)
        await press(until: 1)
        tapMic()
        await finished()
        checkEngine("鍵盤直接錄音也讀前文",
                    engine.state.transcript == "near_meeting_16k|True|你好" && engine.state.refinedText == "有前文")   // 句尾的逗號照規則拿掉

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

        await listeningEdits()

        await talk()
        tapMic()
        await wait(0.1)
        tapMic()   // 上一句還在收尾，這一下不會開始新的
        check("收尾中再按不會又開麥克風", !engine.isRecording && talkKey?.mode == .processing)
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
        check("開麥克風時有說明", panel?.screen == .opening)
        tapMic()
        await wait(0.5)
        check("還沒開好就再按一下是取消", panel?.screen == .idle("") && !engine.isRecording)
        tapMic()
        await wait(WebMicrophone.openLimit + 0.5)
        check("麥克風一直開不了就請使用者開待命",
              panel?.screen == .needsStandby("鍵盤收不到聲音，請開啟待命") && field.text == before && !microphone.isCapturing)
        note("看得出是等太久", RecordingLog.all.first?.kind == .capture && RecordingLog.all.first?.detail == "timeout")

        await reopen()
        check("下次打開鍵盤會再試一次", panel?.screen == .idle(""))
        page("navigator.mediaDevices.getUserMedia = () => Promise.reject(new DOMException('', 'NotAllowedError'))")
        await wait(0.3)
        tapMic()
        await wait(1)
        check("WebKit 不給麥克風就請使用者開待命", panel?.screen == .needsStandby("鍵盤收不到聲音，請開啟待命"))

        main.setStandby(true)
        await wait(0.8)
        check("開了待命就能用", panel?.screen == .idle(""))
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
        checkEngine("中途停頓，最後一句不會漏", engine.state.refinedText == "整理：第一句第二句")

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

    /// 詞彙表的寫法，不用伺服器就能看的部分。
    private func spellingTests() {
        for (heard, words, wanted) in [
            ("赞赞", ["讚讚"], "讚讚"), ("赞赞", [], "讚讚"), ("点赞", [], "點讚"), ("贊", [], "讚"),
            ("赞助，赞成，赞同，赞许，参赞", [], "贊助，贊成，贊同，贊許，參贊"), ("称赞同学", [], "稱讚同學"),
            ("陈宥睿说今天天气很好", ["百煉"], "陳宥睿說今天天氣很好"),
            ("台北出发", ["臺北"], "臺北出發"),
            ("赞助赞助商", ["讚助"], "讚助讚助商"), ("里长伯的里长办公室", ["里長", "裡長伯"], "裡長伯的里長辦公室"),
            ("赞赞😀Qwen赞赞赞", ["讚讚"], "讚讚😀Qwen讚讚讚"), ("", ["讚讚"], ""),
        ] as [(String, [String], String)] {
            let got = Spelling.written(heard, vocabulary: words)
            checkEngine("「\(heard)」詞彙 \(words) → \(got)", got == wanted && Spelling.written(got, vocabulary: words) == got)
        }
        let system = "赞赞".applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? ""
        results.append("系統的簡轉繁：赞赞 → \(system)")
        checkEngine("熱詞附上簡體，一樣的不重複", Spelling.hotWords(["讚讚", "百煉", "Qwen", "讚讚", "赞赞"]) == ["讚讚", "百煉", "Qwen", "赞赞", "百炼"])
        let many = Spelling.hotWords((0..<1500).map { "讚\($0)" })
        checkEngine("熱詞最多 2000 個，使用者的寫法都在", many.count == 2000 && many[1499] == "讚1499" && many[1500] == "赞0")
        let start = CACurrentMediaTime()
        _ = Spelling.written(String(repeating: "这是一段很长的话", count: 250), vocabulary: (0..<1000).map { "讚\($0)號" })
        let took = Int((CACurrentMediaTime() - start) * 1000)
        checkEngine("2000 字配 1000 個詞彙，轉換花 \(took) 毫秒", took < 1000)
    }

    private func vocabularyTests() async {
        spellingTests()
        SharedStore.vocabulary = ["讚讚"]
        Settings.systemPrompt = "自訂規則"
        defer {
            SharedStore.vocabulary = []
            Settings.systemPrompt = ""
        }
        var live = ""
        await speak(asr: "praise", llm: "rules", ready: { !self.engine.state.partialText.isEmpty }, beforeStop: { live = self.engine.state.partialText })
        await until { $0.phase == .refined }
        checkEngine("詞彙：即時文字和正式結果一樣（\(live)）", live == "讚讚，點讚，贊助" && engine.state.transcript == live)
        checkEngine("自訂整理規則時，後面照樣附上修正錯字的規則", engine.state.refinedText == "自訂規則\n\n" + RefineClient.corrections)
        Settings.systemPrompt = ""

        // 交給整理的是原文；假模型會把收到的逐字稿原樣寫回來
        let heard = "赞赞，点赞，赞助", shown = "讚讚，點讚，贊助"
        for (model, name) in [("praise", "一般"), ("praise-slow", "先拿即時文字去整理"), ("praise-drop", "斷線重送")] {
            await speak(asr: model, llm: "echo")
            await until { $0.phase == .refined || $0.phase == .error }
            checkEngine("\(name)：整理收到的是原文，逐字稿是繁體", engine.state.refinedText == "整理：" + heard && engine.state.transcript == shown)
        }
        SharedStore.clearHistory()
        await speak(asr: "praise-slow", llm: "echo")
        let first = engine.sessionID
        engine.startSession()   // 上一句還沒收完就講下一句
        for _ in 0..<100 where !SharedStore.loadHistory().contains(where: { $0.id == first }) { await wait(0.1) }
        let saved = SharedStore.loadHistory().first { $0.id == first }
        engine.endDictation()
        checkEngine("背後補送：整理收到的是原文，歷史的逐字稿是繁體（\(saved?.transcript ?? "")｜\(saved?.refined ?? "")）",
                    saved?.transcript == shown && saved?.refined == "整理：" + heard)
        await until { $0.phase == .refined || $0.phase == .error }
        await speak(asr: "praise", llm: "length")
        await until { ($0.phase == .transcript && !$0.errorMessage.isEmpty) || $0.phase == .error }
        checkEngine("整理失敗，留下的是繁體逐字稿", engine.state.transcript == shown && engine.state.refinedText.isEmpty)

        await speak(asr: "praise", llm: "answer")
        await until { ($0.phase == .transcript && !$0.errorMessage.isEmpty) || $0.phase == .error }
        checkEngine("模型沒有整理而是回答，就留繁體逐字稿", engine.state.transcript == shown && engine.state.refinedText.isEmpty
                    && engine.state.errorMessage.contains("差太多"))
        for (heard, refined, strays) in [
            ("现在外面有下雨吗", "我無法得知現在的天氣，建議你打開天氣 App 查詢。", true),
            ("帮我写一封请假信给老师", "老師您好，我因為身體不舒服，今天想請假一天，謝謝您。", true),
            ("帮我写一封请假信给老师", "幫我寫一封請假信給老師\n\n老師您好，我今天身體不舒服，想請假一天，請您准假，謝謝。", true),
            ("我们先去超市买菜然后回家煮晚餐吃完再去散步然后早点睡觉", "提升生活品質，從規律作息開始，讓你每天都充滿活力", true),
            ("我们先去超市买菜然后回家煮晚餐吃完再去散步然后早点睡觉", "好的", true),
            ("现在外面有下雨吗", "現在外面有下雨嗎？", false),
            ("三百五十元下午三点半百分之五十二零二六年十二月", "350元，下午3:30，50%，2026年12月", false),
            ("嗯嗯嗯嗯那个就是说呃呃呃对对对对对对啊啊啊就是那个好", "好", false),
            ("明天早上三点啊不对不对是后天下午五点在车站碰面", "後天下午5點在車站碰面", false),
            ("我们礼拜三开会不对改成礼拜五好了", "我們禮拜五開會", false),
            ("这个视频的质量跟软件都很好用", "這個影片的品質跟軟體都很好用", false),
            ("我用派森写程式", "我用 Python 寫程式", false),
            ("在见", "再見", false), ("赞赞", "讚讚", false), ("OK", "OK", false), ("好", "好的", false),
        ] as [(String, String, Bool)] {
            checkEngine("\(strays ? "擋下" : "放行")「\(heard)」→「\(refined.prefix(24))」", RefineGuard.strays(refined, from: heard) == strays)
        }
        let long = String(repeating: "今天开会讨论了三个问题然后决定下周再说", count: 150)
        let began = CACurrentMediaTime()
        let far = RefineGuard.strays(Spelling.written(long), from: long)
        checkEngine("將近 3000 字的比對花 \(Int((CACurrentMediaTime() - began) * 1000)) 毫秒", !far)

        let before = "我們約在陳經理的辦公室"
        checkEngine("簡體原文：整理版重複前文會擋下", RefineClient.repeatsContext(before + "頭髮剪好了", transcript: "头发剪好了", before: before))
        checkEngine("簡體原文：真的又講一次就不擋", !RefineClient.repeatsContext(before + "見", transcript: "我们约在陈经理的办公室见", before: before))
        await speak(asr: "words", llm: nil)
        await until { $0.phase == .transcript }
        checkEngine("熱詞帶繁體和簡體，權重 4", engine.state.transcript == "讚讚4|讚讚4")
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
                    && engine.state.transcript == "週五傍晚六點去接小孩再買牛奶" && engine.state.errorMessage.contains("前文"))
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
        send { $0.partialText = "嗯那個週六時點" }
        await wait(0.3)
        send { $0.partialText = "嗯那個週六十點，不對" }
        await wait(0.3)
        if talkKey?.mode != .recording { check("錄音中畫面", false) }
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

    /// 下排按鍵看得到
    private var showsKeys: Bool { key("逗號")?.superview.map { !$0.isHidden && $0.alpha == 1 } ?? false }
    private var talkKey: TalkView? { find(TalkView.self) }
    private func tapMic() { talkKey?.onTap?() }
    private func key(_ label: String) -> KeyButton? {
        let name = ["，": "逗號", "。": "句號", "？": "問號"][label] ?? label
        return find(KeyButton.self) { $0.accessibilityLabel == name }
    }
    /// 和手指點一下一樣：能按的時候才有反應
    private func press(_ label: String) {
        guard let key = key(label), key.isEnabled else { return }
        key.onPress?()
    }
}
