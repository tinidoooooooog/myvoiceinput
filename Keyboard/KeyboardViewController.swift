import UIKit

/// 語音輸入鍵盤。鍵盤擴充不能用麥克風：點麥克風時透過 Darwin notification 通知主 App
///（背景 audio session 待命中）錄音；逐字稿先插入，整理版回來後換上。
/// 畫面全部在 KeyboardPanelView，這裡只管文字輸入與狀態同步。
final class KeyboardViewController: UIInputViewController {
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
    private var lastTranscriptForUndo = ""
    /// 還在整理就接著講下一句時，前面幾句的逐字稿，依序接在目前這句前面。
    private var trail: [(session: String, text: String)] = []
    private var isRecording = false
    private var isWaiting = false        // 已停止錄音，等逐字稿或整理版
    private var touchedSinceInsert = false

    private let tapHaptic = UIImpactFeedbackGenerator(style: .medium)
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
        panel.onUndo = { [weak self] in self?.undoTapped() }
        panel.onSpace = { [weak self] in self?.insertKey(" ") }
        panel.onReturn = { [weak self] in self?.insertKey("\n") }
        panel.onDelete = { [weak self] in
            self?.touchedSinceInsert = true
            self?.textDocumentProxy.deleteBackward()
        }
        panel.orb.levelProvider = { [weak self] in
            let level = SharedStore.audioLevel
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
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 每次打開都是新的一次：清殘留，不認領舊 session
        resetSession()
        panel.showsUndo = false
        panel.globeKey.isHidden = !needsInputModeSwitchKey
        updateHeight()
        updateReturnTitle()
        if hasFullAccess { Shared.defaults.set(true, forKey: Shared.Key.keyboardReady) }
        showIdle(animated: false)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.refreshFromState()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pollTimer?.invalidate()
        cancelSettle()
        if isRecording { stopRecording() }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        updateReturnTitle()
    }

    private func updateHeight() {
        heightConstraint?.constant = traitCollection.verticalSizeClass == .compact
            ? KeyboardPanelView.compactHeight : KeyboardPanelView.regularHeight
    }

    private func updateReturnTitle() {
        switch textDocumentProxy.returnKeyType ?? .default {
        case .send: panel.returnTitle = "傳送"
        case .search, .google, .yahoo: panel.returnTitle = "搜尋"
        case .go: panel.returnTitle = "前往"
        case .next: panel.returnTitle = "下一個"
        case .done: panel.returnTitle = "完成"
        case .join: panel.returnTitle = "加入"
        default: panel.returnTitle = "換行"
        }
    }

    // MARK: - 錄音

    private func micTapped() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        guard SharedStore.engineAlive else { showIdle(); return }
        // 收尾只有幾百毫秒，這時重錄會讓上一句遺失
        if isWaiting, insertedTranscript.isEmpty { return }
        cancelSettle()
        previousSessionID = SharedStore.loadState().sessionID
        let unfinished = isWaiting && cursorFollows(insertedTranscript)
            ? trail + [(activeSessionID, insertedTranscript)] : []
        resetSession()
        trail = unfinished
        isRecording = true
        startedAt = Date().timeIntervalSince1970
        lastHeardAt = startedAt
        panel.showsUndo = false
        shareContext()
        DarwinNotify.post(Shared.Notify.startDictation)
        tapHaptic.impactOccurred()
        panel.render(.recording(seconds: 0, quiet: false))
    }

    /// 密碼欄系統會換成自己的鍵盤；驗證碼、信用卡這類有標示的欄位也不送。
    private func shareContext() {
        let secret: [UITextContentType] = [.password, .newPassword, .oneTimeCode, .creditCardNumber]
        let type = textDocumentProxy.textContentType ?? nil
        guard Settings.usesFieldContext, textDocumentProxy.isSecureTextEntry != true,
              !secret.contains(where: { $0 == type }) else {
            SharedStore.clearContext()
            return
        }
        SharedStore.saveContext(InputContext(
            before: textDocumentProxy.documentContextBeforeInput ?? "",
            after: textDocumentProxy.documentContextAfterInput ?? ""))
    }

    private func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        isWaiting = true
        stoppedAt = Date().timeIntervalSince1970
        DarwinNotify.post(Shared.Notify.stopDictation)
        tapHaptic.impactOccurred(intensity: 0.7)
        panel.render(.processing("聽寫中"))
    }

    private func resetSession() {
        activeSessionID = ""
        insertedTranscript = ""
        insertedRefined = ""
        insertedPartial = ""
        isRecording = false
        isWaiting = false
        touchedSinceInsert = false
        trail = []
    }

    // MARK: - 收尾畫面

    private func showIdle(animated: Bool = true) {
        cancelSettle()
        if !hasFullAccess {
            panel.render(.needsFullAccess, animated: animated)
        } else if !SharedStore.engineAlive {
            panel.render(.needsStandby, animated: animated)
        } else {
            panel.render(.idle("點一下開始說話"), animated: animated)
        }
    }

    private func cancelSettle() {
        settleTimer?.invalidate()
        settleTimer = nil
    }

    private func finish(_ screen: KeyboardPanelView.Screen, hold: TimeInterval) {
        isRecording = false
        isWaiting = false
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

    private func insertKey(_ text: String) {
        touchedSinceInsert = true
        textDocumentProxy.insertText(text)
    }

    private func deleteBackward(count: Int) {
        for _ in 0..<count { textDocumentProxy.deleteBackward() }
    }

    /// 游標前是不是還是我們剛插入的那段。使用者可能已經打字、換行或移動游標，
    /// 這時照字數往回刪會刪到別的內容。
    private func cursorFollows(_ text: String) -> Bool {
        guard let before = textDocumentProxy.documentContextBeforeInput else { return !touchedSinceInsert }
        if before.count >= text.count { return before.hasSuffix(text) }
        // 系統只給游標前的一小段，拿得到的部分吻合就算
        return !touchedSinceInsert && !before.isEmpty && text.hasSuffix(before)
    }

    private func undoTapped() {
        guard !insertedRefined.isEmpty else { return }
        defer {
            insertedRefined = ""
            panel.showsUndo = false
        }
        guard cursorFollows(insertedRefined) else {
            finishProblem("文字改過了，逐字稿在 App 的歷史裡")
            return
        }
        deleteBackward(count: insertedRefined.count)
        textDocumentProxy.insertText(lastTranscriptForUndo)
        tapHaptic.impactOccurred(intensity: 0.7)
        finish(.idle("已改回逐字稿"), hold: 1.6)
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
        let s = SharedStore.loadState()
        applyLateRefined()
        guard isRecording || isWaiting else {
            if settleTimer == nil { showIdle() }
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
        if !SharedStore.engineAlive {
            resetSession()
            finishProblem("待命中斷了，請重新開啟")
            return
        }
        let now = Date().timeIntervalSince1970
        // 主 App 還活著卻沒接到、或收尾卡住時的保險；主 App 自己最慢約 30 秒就會回報失敗
        let unanswered = activeSessionID.isEmpty && now - startedAt > 5
        let stuck = isWaiting && now - max(stoppedAt, s.updatedAt) > 60
        if unanswered || stuck {
            let kept = !insertedTranscript.isEmpty
            if isRecording { DarwinNotify.post(Shared.Notify.stopDictation) }
            resetSession()
            finishProblem(kept ? "沒整理成功，先留逐字稿" : "沒有回應，再說一次")
            return
        }
        if isRecording {
            panel.render(.recording(seconds: Int(now - startedAt), quiet: now - lastHeardAt > 3))
        }
        guard !activeSessionID.isEmpty, s.sessionID == activeSessionID else { return }

        switch s.phase {
        case .recording, .finalizing:
            // 即時逐字輸入：新字往後加、修正就刪舊換新
            if s.partialText != insertedPartial {
                let common = zip(insertedPartial, s.partialText).prefix(while: { $0 == $1 }).count
                deleteBackward(count: insertedPartial.count - common)
                let suffix = String(s.partialText.dropFirst(common))
                if !suffix.isEmpty { textDocumentProxy.insertText(suffix) }
                insertedPartial = s.partialText
            }
            if s.phase == .finalizing, isRecording {
                isRecording = false
                isWaiting = true
                panel.render(.processing("聽寫中"))
            }
        case .transcript, .refining:
            insertTranscript(s.transcript)
            if !s.errorMessage.isEmpty {
                finishProblem("沒整理成功，先留逐字稿")
            } else if s.phase == .refining {
                isRecording = false
                isWaiting = true
                panel.render(.processing("整理中"))
            } else if !Settings.refineEnabled {
                finishDone("好了")
            }
        case .refined:
            insertTranscript(s.transcript)
            replaceWithRefined(s.refinedText, retry: true)
        case .error:
            let salvage = !s.refinedText.isEmpty ? s.refinedText : s.transcript
            if salvage.isEmpty {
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
            trail[index] = (session: "", text: late[1])
        }
    }

    private func insertTranscript(_ text: String) {
        guard !text.isEmpty, text != insertedTranscript, insertedRefined.isEmpty else { return }
        if !insertedTranscript.isEmpty {
            // 正式結果晚到、比剛才的完整：補上缺的字。對不上就等下次輪詢
            guard cursorFollows(insertedTranscript) else { return }
            deleteBackward(count: insertedTranscript.count)
        }
        deleteBackward(count: insertedPartial.count)
        insertedPartial = ""
        textDocumentProxy.insertText(text)
        insertedTranscript = text
        lastTranscriptForUndo = text
        touchedSinceInsert = false
    }

    private func replaceWithRefined(_ text: String, retry: Bool) {
        guard isWaiting || isRecording, insertedRefined.isEmpty, !text.isEmpty else { return }
        guard text != insertedTranscript else { finishDone("好了"); return }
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
        lastTranscriptForUndo = SharedStore.loadState().transcript
        touchedSinceInsert = false
        finishDone("整理好了")
        panel.showsUndo = true
    }
}
