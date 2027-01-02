import AVFoundation
import Combine
import UIKit

/// 語音輸入鍵盤。逐字稿先插入，整理版回來後換上。錄音有兩條路，每次按下只走其中一條：
/// - 待命中：透過 Darwin notification 請主 App 錄。
/// - 沒開待命：鍵盤自己錄（WebMicrophone），辨識和整理用同一套引擎。開不了就請使用者開待命。
/// 畫面全部在 KeyboardPanelView，這裡只管文字輸入與狀態同步。
class KeyboardViewController: UIInputViewController {
    private let panel = KeyboardPanelView()
    private var heightConstraint: NSLayoutConstraint?

    private var observers: [AnyObject] = []
    private var pollTimer: Timer?
    private var settleTimer: Timer?

    private var activeSessionID = ""
    private var previousSessionID = ""
    private var startedAt: TimeInterval = 0
    private var stoppedAt: TimeInterval = 0
    private var lastHeardAt: TimeInterval = 0
    private var insertedTranscript = ""
    private var insertedPartial = ""
    private var insertedRefined = ""
    private var fullTranscript = ""      // 整理版換上時的完整逐字稿，復原後可以放回
    /// 還在整理就接著講下一句時，前面幾句的逐字稿，依序接在目前這句前面。
    private var trail: [(session: String, text: String)] = []
    private var isRecording = false
    private var isWaiting = false        // 已停止錄音，等逐字稿或整理版
    private var touchedSinceInsert = false

    // 聆聽中手動改字：改好輸入框，再告訴錄音的那一邊；它照做之前送來的文字都是舊的，不理
    private var edits: [SpokenEdit] = []
    private var editCount = 0
    private var showsNew = false         // 畫面上有上次改過之後新講的字
    private var changedBefore = false    // 連講話前就有的字也動到了
    private var deletedAt: TimeInterval = 0
    private var returnedAt: TimeInterval?    // 剛按了換行，還沒確定這個輸入框收不收

    /// 開始說話的那個輸入框。離開它就停，結果也只能寫回它。
    private var document: UUID?
    private var anchor = ""              // 開始說話時游標前的文字
    private var seesText = false         // 這個 App 會把輸入框的文字告訴鍵盤
    private var mismatchSince: TimeInterval?
    private var isShowing = false
    private var notice: String?          // 自動結束的提示，留在待命畫面上直到下次說話

    private lazy var editor = FieldEditor(field: { [unowned self] in self.textDocumentProxy },
                                          documentID: { [unowned self] in self.documentID })
    private var replacedText = ""        // 開始說話時選取的文字，第一個字寫進去就會被換掉

    let microphone = WebMicrophone()
    private var recorder: RecordingEngine { .keyboard }
    private var direct = false           // 這一句是鍵盤自己錄的
    private var openingSince: TimeInterval?   // 正在開麥克風，還沒開始收音
    private var blocked: String?         // 鍵盤開不了麥克風；這次打開鍵盤期間都改用待命
    private var recorderState: AnyCancellable?
    private var canRecordHere: Bool { Settings.keyboardRecording && blocked == nil }

    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private let tapHaptic = UIImpactFeedbackGenerator(style: .light)
    private let doneHaptic = UINotificationFeedbackGenerator()

    override func viewDidLoad() {
        super.viewDidLoad()
        // 透明才會露出系統自己的鍵盤底色，淺色、深色與各版 iOS 都會一致
        view.backgroundColor = .clear
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panel)
        let height = panel.heightAnchor.constraint(equalToConstant: KeyboardPanelView.regularHeight)
        height.priority = UILayoutPriority(999)
        heightConstraint = height
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            panel.topAnchor.constraint(equalTo: view.topAnchor),
            panel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            height,
        ])
        panel.onMic = { [weak self] in self?.micTapped() }
        panel.onOpenApp = { [weak self] in self?.openMainApp() }
        panel.onUndo = { [weak self] in self?.editor.undo() }
        panel.onPutBack = { [weak self] in self?.editor.putBack() }
        panel.onType = { [weak self] in self?.typeKey($0) }
        panel.onDelete = { [weak self] joins in
            self?.deletedAt = ProcessInfo.processInfo.systemUptime
            self?.change(joins: joins) { $0.delete(continuing: joins) }
        }
        panel.onHoldDelete = { [weak self] fast in
            self?.deletedAt = ProcessInfo.processInfo.systemUptime
            self?.change(joins: true) { $0.hold(fast: fast) }
        }
        editor.onChange = { [weak self] in
            guard let self else { return }
            if self.isRecording { self.sentenceChanged() }
            self.panel.canUndo = self.editor.canUndo
            self.panel.canPutBack = self.editor.canPutBack
        }
        editor.onSaid = { [weak self] in self?.panel.announce($0) }
        editor.onProblem = { [weak self] in self?.finishProblem($0) }
        panel.talk.levelProvider = { [weak self] in
            guard self?.openingSince == nil else { return 0 }   // 麥克風還沒開好，不能裝作聽到了
            let level = self?.direct == true ? RecordingEngine.keyboard.level : SharedStore.audioLevel
            if level > 0.12 { self?.lastHeardAt = Date().timeIntervalSince1970 }
            return CGFloat(level)
        }
        panel.globeKey.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        registerForTraitChanges([UITraitVerticalSizeClass.self]) { (controller: KeyboardViewController, _) in
            controller.updateHeight()
        }
        observers.append(DarwinNotify.observe(Shared.Notify.stateChanged) { [weak self] in
            DispatchQueue.main.async { self?.refreshFromState() }
        })
        recorderState = recorder.$state.receive(on: DispatchQueue.main).sink { [weak self] _ in
            if self?.direct == true { self?.refreshFromState() }
        }
        microphone.onAudio = { RecordingEngine.keyboard.ingest($0, loudness: $1) }
        microphone.onLost = { code in
            RecordingLog.failed(RecordingEngine.keyboard.sessionID, .capture, code)
            RecordingEngine.keyboard.microphoneLost()
        }
        // 換 App、回主畫面或鎖定螢幕時，鍵盤不一定會收到 viewWillDisappear。
        // 只看進背景；HostWillResignActive 連拉下控制中心都會發，不能用
        NotificationCenter.default.addObserver(self, selector: #selector(hostEnteredBackground),
                                               name: .NSExtensionHostDidEnterBackground, object: nil)
        for name in [Notification.Name.NSExtensionHostWillEnterForeground, .NSExtensionHostDidBecomeActive] {
            NotificationCenter.default.addObserver(self, selector: #selector(hostReturned), name: name, object: nil)
        }
    }

    @objc private func hostEnteredBackground() {
        isShowing = false
        editor.clear()
        leave()
        microphone.unload()
    }

    @objc private func hostReturned() {
        guard viewIfLoaded?.window != nil else { return }
        isShowing = true
        prepareMicrophone()
    }

    /// 先把收音頁面載好，按下就能馬上開始。這時不開麥克風；待命中用不到就不載。
    private func prepareMicrophone() {
        if hasFullAccess, canRecordHere, !SharedStore.engineAlive { microphone.prepare(in: view) }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 每次打開都是新的一次：清殘留，不認領舊 session。
        // 上一個鍵盤要是被系統直接關掉、錄音還開著，這時就停
        if SharedStore.loadState().phase == .recording { DarwinNotify.post(Shared.Notify.leaveDictation) }
        SharedStore.recoverDrafts()
        resetSession()
        isShowing = true
        notice = nil
        blocked = AVAudioApplication.shared.recordPermission == .denied ? "還沒允許麥克風，請開啟待命" : nil
        prepareMicrophone()
        editor.clear()
        tapHaptic.prepare()
        panel.showsGlobe = needsInputModeSwitchKey
        updateHeight()
        updateReturnTitle()
        if hasFullAccess { Shared.defaults.set(true, forKey: Shared.Key.keyboardReady) }
        showIdle(animated: false)
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func tick() {
        refreshFromState()
        if isRecording || isWaiting { SharedStore.keyboardBeat = uptime }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pollTimer?.invalidate()
        cancelSettle()
        isShowing = false
        editor.clear()
        leave()
        microphone.unload()
    }

    /// 通知正在錄的那一邊。鍵盤自己錄時不發通知，主 App 才不會也跟著動。
    private func tell(_ command: String) {
        if !direct {
            DarwinNotify.post(command)
        } else if command == Shared.Notify.stopDictation {
            recorder.endDictation()
        } else {
            recorder.keyboardLeft()
        }
    }

    /// 離開這個輸入框：錄音中就停，結果只進歷史，不再寫任何字。已經貼進去的字留在原處。
    private func leave() {
        guard isRecording || isWaiting else { return }
        if openingSince != nil { return cancelOpening() }
        let wasRecording = isRecording
        tell(Shared.Notify.leaveDictation)
        resetSession()
        editor.clear()
        if wasRecording {
            doneHaptic.notificationOccurred(.warning)
            finish(.idle("已自動結束"), hold: 1.5)   // 存好之後會換成「內容在歷史紀錄」
        } else {
            showIdle()
        }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        updateReturnTitle()
        if !isRecording, !isWaiting { editor.hostChanged() }
    }

    private func updateHeight() {
        heightConstraint?.constant = traitCollection.verticalSizeClass == .compact
            ? KeyboardPanelView.compactHeight : KeyboardPanelView.regularHeight
    }

    private func updateReturnTitle() {
        panel.returnSends = textDocumentProxy.returnKeyType ?? .default != .default
        switch textDocumentProxy.returnKeyType ?? .default {
        case .send: panel.returnTitle = "傳送"
        case .search, .google, .yahoo: panel.returnTitle = "搜尋"
        case .go: panel.returnTitle = "前往"
        case .next: panel.returnTitle = "下一個"
        case .done: panel.returnTitle = "完成"
        case .join: panel.returnTitle = "加入"
        default: panel.returnTitle = ""
        }
    }

    // MARK: - 錄音

    private func micTapped() {
        if openingSince != nil { cancelOpening() } else if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        let standby = SharedStore.engineAlive   // 待命開著就照舊由主 App 錄，不會兩邊同時錄
        guard standby || canRecordHere else { showIdle(); return }
        if editor.isPeeking { return editor.whenFree { [weak self] in if self?.isRecording == false { self?.startRecording() } } }
        // 收尾只有幾百毫秒，這時重錄會讓上一句遺失
        if isWaiting && insertedTranscript.isEmpty { return }
        cancelSettle()
        previousSessionID = SharedStore.loadState().sessionID
        let unfinished = isWaiting && cursorFollows(insertedTranscript)
            ? trail + [(activeSessionID, insertedTranscript)] : []
        if !unfinished.isEmpty { recordSentence() }
        resetSession()
        editor.dropOffer()
        trail = unfinished
        isRecording = true
        isShowing = true
        notice = nil
        document = documentID
        anchor = textDocumentProxy.documentContextBeforeInput ?? ""
        replacedText = textDocumentProxy.selectedText ?? ""
        editor.beginSentence()
        SharedStore.keyboardBeat = uptime
        startedAt = Date().timeIntervalSince1970
        lastHeardAt = startedAt
        direct = !standby
        // 先開始收音，再震動、再動畫：畫面怎麼動都不會拖慢收音
        if direct { return openMicrophone() }
        if let context = fieldContext { SharedStore.saveContext(context) } else { SharedStore.clearContext() }
        DarwinNotify.post(Shared.Notify.startDictation)
        tapHaptic.impactOccurred()
        panel.render(.recording(quiet: false))
        microphone.unload()   // 待命是後來才開的：收音頁面用不到了
    }

    // MARK: 鍵盤直接錄音

    private func openMicrophone() {
        openingSince = uptime
        microphone.open(in: view, noiseReduction: Settings.noiseReduction) { [weak self] problem in
            self?.microphoneOpened(problem)
        }
        tapHaptic.impactOccurred()
        panel.render(.opening)
    }

    private func microphoneOpened(_ problem: String?) {
        guard let since = openingSince else { return microphone.close() }
        openingSince = nil
        if let problem {
            let allowed = AVAudioApplication.shared.recordPermission == .granted
            RecordingLog.failed(UUID().uuidString, allowed ? .capture : .permission, problem)
            blocked = allowed ? "鍵盤收不到聲音，請開啟待命" : "還沒允許麥克風，請開啟待命"
            resetSession()
            doneHaptic.notificationOccurred(.warning)
            showIdle()
            return
        }
        // 開麥克風的空檔可能改過字，從現在的樣子開始算
        replacedText = textDocumentProxy.selectedText ?? ""
        editor.beginSentence()
        recorder.closeMicrophone = { [weak self] in self?.releaseMicrophone() }
        recorder.startSession(context: fieldContext?.clipped, source: .keyboard)
        activeSessionID = recorder.sessionID
        RecordingLog.update(activeSessionID) { $0.opened = self.uptime - since }
        startedAt = Date().timeIntervalSince1970
        lastHeardAt = startedAt
        panel.render(.recording(quiet: false))
    }

    /// 還沒開始收音就又按一下、或離開了：什麼都沒錄到，直接回到原本的畫面。
    private func cancelOpening() {
        microphone.close()
        resetSession()
        showIdle()
    }

    private func releaseMicrophone() {
        microphone.close()
        let id = recorder.sessionID
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [microphone] in
            // 馬上又開始講下一句的話，這時開著的是下一句的
            guard !RecordingEngine.keyboard.isRecording else { return }
            RecordingLog.update(id) { $0.released = !microphone.isCapturing }
        }
    }

    /// 密碼欄系統會換成自己的鍵盤；驗證碼、信用卡這類有標示的欄位也不送。
    private var fieldContext: InputContext? {
        let secret: [UITextContentType] = [.password, .newPassword, .oneTimeCode, .creditCardNumber]
        let type = textDocumentProxy.textContentType ?? nil
        guard Settings.usesFieldContext, textDocumentProxy.isSecureTextEntry != true,
              !secret.contains(where: { $0 == type }) else { return nil }
        return InputContext(before: textDocumentProxy.documentContextBeforeInput ?? "",
                            after: textDocumentProxy.documentContextAfterInput ?? "")
    }

    private func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        isWaiting = true
        stoppedAt = Date().timeIntervalSince1970
        tell(Shared.Notify.stopDictation)
        tapHaptic.impactOccurred(intensity: 0.7)
        panel.render(.processing)
    }

    private func resetSession() {
        activeSessionID = ""
        openingSince = nil
        insertedTranscript = ""
        insertedRefined = ""
        insertedPartial = ""
        fullTranscript = ""
        isRecording = false
        isWaiting = false
        touchedSinceInsert = false
        trail = []
        document = nil
        anchor = ""
        replacedText = ""
        seesText = false
        mismatchSince = nil
        edits = []
        editCount = 0
        if !SharedStore.edits.isEmpty { SharedStore.edits = [] }
        showsNew = false
        changedBefore = false
        returnedAt = nil
        editor.endSentence()
    }

    // MARK: - 收尾畫面

    private func showIdle(animated: Bool = true) {
        cancelSettle()
        if !hasFullAccess {
            panel.render(.needsFullAccess, animated: animated)
        } else if !SharedStore.engineAlive, !canRecordHere {
            panel.render(.needsStandby(blocked ?? "先開啟待命，才能說話"), animated: animated)
        } else {
            if isShowing, let new = SharedStore.takeNotice() { notice = new }
            panel.render(.idle(notice ?? ""), animated: animated)
        }
    }

    private func cancelSettle() {
        settleTimer?.invalidate()
        settleTimer = nil
    }

    private func finish(_ screen: KeyboardPanelView.Screen, hold: TimeInterval) {
        // 先記好這一句，黑色縮回去的同時復原鍵就亮
        if isRecording || isWaiting { recordSentence() }
        isRecording = false
        isWaiting = false
        if !SharedStore.edits.isEmpty { SharedStore.edits = [] }
        panel.render(screen)
        cancelSettle()
        settleTimer = Timer.scheduledTimer(withTimeInterval: hold, repeats: false) { [weak self] _ in
            self?.settleTimer = nil
            self?.showIdle()
        }
    }

    private func finishDone(_ text: String) {
        doneHaptic.notificationOccurred(.success)
        finish(.done(text), hold: 1.1)
    }

    private func finishProblem(_ text: String) {
        doneHaptic.notificationOccurred(.warning)
        finish(.problem(text), hold: 4)
    }

    /// 伺服器原始錯誤太長，鍵盤只講下一步；完整訊息在主 App 看得到。
    private func short(_ message: String) -> String {
        message.isEmpty || message.count > 16 ? "沒辨識成功，再說一次" : message
    }

    // MARK: - 文字

    private func typeKey(_ text: String) {
        if isRecording, text == "\n" {
            guard textDocumentProxy.returnKeyType ?? .default == .default else { return }
            returnedAt = uptime
        }
        change { $0.type(text) }
        // 送出、搜尋這類動作之後，輸入框已經是另一回事了
        if text == "\n", textDocumentProxy.returnKeyType ?? .default != .default { editor.clear() }
    }

    // MARK: 聆聽中手動改字

    /// 所有按鍵的改動都從這裡走。聆聽中先讓 editor 知道這一句現在的樣子，改完由 sentenceChanged 接手。
    private func change(joins: Bool = false, _ action: (FieldEditor) -> Void) {
        touchedSinceInsert = true
        if openingSince != nil {
            startedAt = Date().timeIntervalSince1970   // 還沒開始講，改的是原本的字：等一下重新讀一次
        } else if isRecording, !editor.isPeeking, !(joins && editor.isDeleting) {
            let fresh = insertedPartial.isEmpty && editCount == 0
            let before = textDocumentProxy.documentContextBeforeInput ?? ""
            if fresh, anchor.isEmpty { anchor = before }
            editor.continueSentence(base: anchor, inserted: insertedPartial, replaced: fresh ? "" : replacedText,
                                    blind: !seesText && before.isEmpty)
        }
        action(editor)
    }

    /// 輸入框已經改好。刪掉的、留下的都以它為準，告訴錄音的那一邊。
    private func sentenceChanged() {
        guard openingSince == nil, let sentence = editor.sentence,
              sentence.inserted != insertedPartial || sentence.base != anchor else { return }
        if sentence.base != anchor { changedBefore = true }
        insertedPartial = sentence.inserted
        anchor = sentence.base
        replacedText = sentence.removed
        mismatchSince = nil
        let before = changedBefore && fieldContext != nil ? String(anchor.suffix(500)) : nil
        tell(SpokenEdit(number: editCount + 1, mark: editor.typed ?? "", kept: insertedPartial, cuts: showsNew, before: before))
    }

    private func tell(_ edit: SpokenEdit) {
        editCount = edit.number
        showsNew = false
        if direct { return recorder.edit(edit) }
        // 按住時一秒十幾次：只差留下的字的，留最後一次就好
        if let last = edits.last, last.mark.isEmpty, !last.cuts, edit.mark.isEmpty, !edit.cuts { edits.removeLast() }
        edits.append(edit)
        SharedStore.edits = edits
        DarwinNotify.post(Shared.Notify.editDictation)
    }

    /// 還在刪的時候先不寫新的字，免得剛寫進去就被刪掉。
    private var isDeleting: Bool { panel.isHoldingDelete || editor.isPeeking || uptime - deletedAt < 0.4 }

    /// 有些單行輸入框不收換行。沒收的話，記錄也要拿掉，不然之後會多刪一個字。
    private func returnSettled() -> Bool {
        guard let at = returnedAt else { return true }
        let text = textDocumentProxy.documentContextBeforeInput ?? ""
        if insertedPartial.hasSuffix("\n"), seesText, !text.isEmpty, text.last != "\n" {
            guard uptime - at > 0.6 else { return false }
            insertedPartial.removeLast()
            tell(SpokenEdit(number: editCount + 1, kept: insertedPartial, cuts: showsNew))
        }
        returnedAt = nil
        return true
    }

    /// 剛寫進輸入框的這一句記成一步，之後可以整句拿掉。
    private func recordSentence() {
        let text = [insertedRefined, insertedTranscript, insertedPartial].first { !$0.isEmpty } ?? ""
        guard !text.isEmpty else { return editor.endSentence() }   // 是不是還在原處，等真的要復原時再核對
        editor.record(base: anchor, replaced: replacedText, inserted: text,
                      raw: insertedRefined.isEmpty ? "" : fullTranscript, session: activeSessionID)
    }

    private func deleteBackward(count: Int) {
        for _ in 0..<count { textDocumentProxy.deleteBackward() }
    }

    /// 新字往後加，修正就刪舊換新。一樣的部分不動。
    private func rewrite(_ old: String, as new: String) {
        let common = zip(old, new).prefix { $0 == $1 }.count
        deleteBackward(count: old.count - common)
        let rest = String(new.dropFirst(common))
        if !rest.isEmpty { textDocumentProxy.insertText(rest) }
    }

    /// 游標前是不是還是我們剛插入的那段。使用者可能已經打字、換行或移動游標，
    /// 這時照字數往回刪會刪到別的內容。
    private func cursorFollows(_ text: String) -> Bool {
        guard sameDocument() else { return false }
        // 有些 App 只給這一行，句尾是換行的話就什麼都沒有
        let isNewLine = text.last == "\n" && textDocumentProxy.hasText
        guard let before = textDocumentProxy.documentContextBeforeInput else { return !touchedSinceInsert && (!seesText || isNewLine) }
        if before.count >= text.count {
            if !text.isEmpty, before.hasSuffix(text) { seesText = true }
            return before.hasSuffix(text)
        }
        // 系統只給游標前的一小段，拿得到的部分吻合就算
        return !touchedSinceInsert && (!before.isEmpty || isNewLine) && text.hasSuffix(before)
    }

    /// 官方用來分辨輸入框的編號。宣告是一定有值，但系統內部可能是空的，直接讀會閃退。
    private var documentID: UUID? {
        let name = NSSelectorFromString("documentIdentifier")
        guard let proxy = textDocumentProxy as? NSObject, proxy.responds(to: name) else { return nil }
        return proxy.perform(name)?.takeUnretainedValue() as? UUID
    }

    /// 只比字母、數字和漢字：有些 App 會自己改空白或標點。
    private func letters(_ text: String) -> String { text.filter { $0.isLetter || $0.isNumber } }

    private func sameDocument() -> Bool {
        guard let id = documentID, let document, id != document else { return true }
        // 編號變了，但我們剛寫的字還在游標前：是同一個輸入框
        let mine = letters([insertedRefined, insertedTranscript, insertedPartial].first { !$0.isEmpty } ?? "")
        guard mine.count >= 2, letters(textDocumentProxy.documentContextBeforeInput ?? "").hasSuffix(mine) else { return false }
        self.document = id
        return true
    }

    private enum Place { case here, unsure, left }

    /// 還在開始說話的那個位置嗎？同一個 App 換對話時，輸入框編號可能不變，所以也看游標前的文字。
    /// 剛插入的字要一下子才讀得到，對不上時先停止寫字，超過 1 秒才算離開。
    private func place() -> Place {
        guard sameDocument() else { return .left }
        let text = textDocumentProxy.documentContextBeforeInput ?? ""
        // 逐字稿插入之後，換整理版前自己會再確認
        guard insertedTranscript.isEmpty else {
            if text.hasSuffix(insertedTranscript) { seesText = true }
            return .here
        }
        let now = uptime
        if insertedPartial.isEmpty, editCount == 0, isRecording, Date().timeIntervalSince1970 - startedAt < 0.5 {
            anchor = text   // 鍵盤剛打開時，系統可能還沒把文字送來
            return .here
        }
        let before = letters(text), expected = letters(anchor + insertedPartial)
        let length = min(before.count, expected.count)
        // 有些 App 只給這一行：聆聽中按了換行，游標前就是空的。整個輸入框都空了則是送出了
        let isNewLine = text.isEmpty && insertedPartial.last == "\n" && textDocumentProxy.hasText
        let matches = length > 0 ? before.suffix(length) == expected.suffix(length) : before.isEmpty == expected.isEmpty || isNewLine
        if matches {
            if length > 0 { seesText = true }
            mismatchSince = nil
            return .here
        }
        // 有些 App 從不提供文字，這時只能靠編號
        guard seesText || expected.isEmpty else { return .here }
        let since = mismatchSince ?? now
        mismatchSince = since
        return now - since > 1 ? .left : .unsure
    }

    private func openMainApp() {
        guard let url = URL(string: "voiceinput://standby") else { return }
        var responder: UIResponder? = self
        while let r = responder {
            if let app = r as? UIApplication {
                app.open(url)
                return
            }
            responder = r.next
        }
        extensionContext?.open(url, completionHandler: nil)
    }

    // MARK: - 狀態同步（先貼後換）

    private func refreshFromState() {
        guard isShowing else { return }
        // 鍵盤被系統暫停過：主 App 早就當作離開而停了，回來也不補貼
        if isRecording || isWaiting, uptime - SharedStore.keyboardBeat > RecordingLimit.keyboard { leave() }
        let s = direct ? recorder.state : SharedStore.loadState()
        if !isDeleting { applyLateRefined() }
        guard isRecording || isWaiting else {
            if settleTimer == nil { showIdle() }
            editor.check()
            return
        }
        if openingSince != nil {
            if place() == .left { leave() }
            return
        }
        if activeSessionID.isEmpty {
            if !s.sessionID.isEmpty, s.sessionID != previousSessionID {
                activeSessionID = s.sessionID
            } else if s.phase == .error, s.updatedAt >= startedAt {
                finishProblem(short(s.errorMessage))
                return
            }
        }
        // 主 App 被系統收掉時狀態不會再更新，別讓畫面一直停在錄音中
        if !direct, !SharedStore.engineAlive {
            resetSession()
            finishProblem("待命中斷了，請重新開啟")
            return
        }
        let now = Date().timeIntervalSince1970
        // 主 App 還活著卻沒接到、或收尾卡住時的保險。引擎自己會回報失敗，最慢是重送兩次，
        // 每次最多「錄音長度加 15 秒」，所以越長的錄音要等越久
        let unanswered = activeSessionID.isEmpty && now - startedAt > 5
        let stuck = isWaiting && now - max(stoppedAt, s.updatedAt) > 60 + 2 * max(0, stoppedAt - startedAt)
        if unanswered || stuck {
            let kept = !insertedTranscript.isEmpty
            if isRecording { tell(Shared.Notify.stopDictation) }
            recordSentence()
            resetSession()
            finishProblem(kept ? "沒整理成功，先留逐字稿" : "沒有回應，再說一次")
            return
        }
        if isRecording {
            panel.render(.recording(quiet: now - lastHeardAt > 3))
        }
        if s.left, !activeSessionID.isEmpty, s.sessionID == activeSessionID { return leave() }
        // 手指還在刪，輸入框來不及更新：先不核對位置，也不寫新的字
        if isDeleting { return mismatchSince = nil }
        switch place() {
        case .left: leave(); return
        case .unsure: return
        case .here: break
        }
        guard !activeSessionID.isEmpty, s.sessionID == activeSessionID, returnSettled() else { return }
        // 手動改的還沒傳到，這份文字是改之前的
        guard s.edits == editCount || s.phase == .error else {
            // 剛好在自動結束的那一刻改字，錄音那邊已經收尾了：留著畫面上的，不拿舊的蓋掉
            if [.transcript, .refining, .refined].contains(s.phase) { finishProblem("文字改過了，整理版在 App 的歷史裡") }
            return
        }

        switch s.phase {
        case .recording, .finalizing:
            // 即時逐字輸入
            if s.partialText != insertedPartial {
                rewrite(insertedPartial, as: s.partialText)
                insertedPartial = s.partialText
            }
            showsNew = s.hasNew
            if s.phase == .finalizing, isRecording {
                isRecording = false
                isWaiting = true
                stoppedAt = now
                panel.render(.processing)
            }
        case .transcript, .refining:
            insertTranscript(s.transcript)
            if !s.errorMessage.isEmpty {
                finishProblem("沒整理成功，先留逐字稿")
            } else if s.phase == .refining {
                isRecording = false
                isWaiting = true
                panel.render(.processing)
            } else if !Settings.refineEnabled {
                finishDone("寫好了")
            }
        case .refined:
            insertTranscript(s.transcript)
            replaceWithRefined(s.refinedText, retry: true)
        case .error:
            let salvage = !s.refinedText.isEmpty ? s.refinedText : s.transcript
            if salvage.isEmpty, editCount > 0, s.errorMessage == RecordingEngine.silentMessage {
                finish(.idle(""), hold: 0)   // 講的都自己刪掉了，不是沒聽到
            } else if salvage.isEmpty {
                finishProblem(short(s.errorMessage))
            } else {
                UIPasteboard.general.string = salvage
                finishProblem("已複製，長按就能貼上")
            }
        case .idle:
            break
        }
    }

    /// 上一句的整理版晚到：把它和後面已經輸入的內容一起重排，游標仍在最後。
    private func applyLateRefined() {
        guard !trail.isEmpty else { return }
        for late in SharedStore.lateRefined where late.count == 2 {
            guard let index = trail.firstIndex(where: { $0.session == late[0] }) else { continue }
            let current = [insertedRefined, insertedTranscript, insertedPartial].first { !$0.isEmpty } ?? ""
            let after = trail[(index + 1)...].map(\.text).joined() + current
            let old = trail[index].text + after
            // 對不上就先不動，下次輪詢再試；使用者改過文字就永遠不換，整理版在歷史裡
            guard cursorFollows(old) else { return }
            deleteBackward(count: old.count)
            textDocumentProxy.insertText(late[1] + after)
            editor.refined(session: late[0], text: late[1])
            let oldTrail = trail.map(\.text).joined()
            trail[index] = (session: "", text: late[1])
            if anchor.hasSuffix(oldTrail) { anchor.removeLast(oldTrail.count) }
            anchor += trail.map(\.text).joined()
        }
    }

    private func insertTranscript(_ text: String) {
        guard !text.isEmpty, text != insertedTranscript, insertedRefined.isEmpty else { return }
        if !insertedTranscript.isEmpty {
            // 正式結果晚到、比剛才的完整：補上缺的字。對不上就等下次輪詢
            guard cursorFollows(insertedTranscript) else { return }
        }
        rewrite(insertedTranscript.isEmpty ? insertedPartial : insertedTranscript, as: text)
        insertedPartial = ""
        insertedTranscript = text
        touchedSinceInsert = false
    }

    private func replaceWithRefined(_ text: String, retry: Bool) {
        guard isWaiting || isRecording, insertedRefined.isEmpty, !text.isEmpty else { return }
        guard text != insertedTranscript else { finishDone("寫好了"); return }
        guard cursorFollows(insertedTranscript) else {
            // 剛插入時系統給的上下文可能還沒更新，隔一下再確認一次
            if retry {
                let session = activeSessionID
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    guard let self, self.activeSessionID == session else { return }
                    self.replaceWithRefined(text, retry: false)
                }
            } else {
                finishProblem("文字改過了，整理版在 App 的歷史裡")
            }
            return
        }
        deleteBackward(count: insertedTranscript.count)
        textDocumentProxy.insertText(text)
        insertedRefined = text
        fullTranscript = direct ? recorder.state.transcript : SharedStore.loadState().transcript
        touchedSinceInsert = false
        finishDone("寫好了")
    }
}
