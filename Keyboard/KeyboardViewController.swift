import UIKit

/// 語音輸入鍵盤。
/// 鍵盤擴充不能用麥克風：按住麥克風鍵時，透過 Darwin notification 通知
/// 主 App（背景 audio session 待命中）開始錄音；partial 顯示在鍵盤上；
/// 放開後逐字稿先插入（先貼），整理版回來後刪舊文換整理版（後換）；
/// undo 鍵可退回逐字稿。
final class KeyboardViewController: UIInputViewController {
    private let statusLabel = UILabel()
    private let partialLabel = UILabel()
    private let micButton = UIButton(type: .system)
    private let undoButton = UIButton(type: .system)
    private let nextKeyboardButton = UIButton(type: .system)
    private let openAppButton = UIButton(type: .system)

    private var observers: [AnyObject] = []
    private var pollTimer: Timer?
    private var activeSessionID = ""
    private var insertedTranscript = ""   // 已插入的逐字稿（待換）
    private var insertedRefined = ""      // 已插入的整理版（可 undo）
    private var lastTranscriptForUndo = ""

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        observers.append(DarwinNotify.observe(Shared.Notify.stateChanged) { [weak self] in
            DispatchQueue.main.async { self?.refreshFromState() }
        })
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshFromState()
        // Darwin notification 偶有遺漏，錄音期間輔助輪詢
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.refreshFromState()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pollTimer?.invalidate()
    }

    // MARK: - UI
    private func buildUI() {
        view.backgroundColor = .systemBackground

        statusLabel.font = .systemFont(ofSize: 13)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 2

        partialLabel.font = .systemFont(ofSize: 16)
        partialLabel.numberOfLines = 3
        partialLabel.textAlignment = .center

        micButton.setTitle("🎤 按住說話", for: .normal)
        micButton.titleLabel?.font = .systemFont(ofSize: 20, weight: .semibold)
        micButton.backgroundColor = .systemBlue
        micButton.setTitleColor(.white, for: .normal)
        micButton.layer.cornerRadius = 14
        micButton.addTarget(self, action: #selector(micDown), for: .touchDown)
        micButton.addTarget(self, action: #selector(micUp),
                            for: [.touchUpInside, .touchUpOutside, .touchCancel])

        undoButton.setTitle("↩︎ 退回逐字稿", for: .normal)
        undoButton.isHidden = true
        undoButton.addTarget(self, action: #selector(undoTapped), for: .touchUpInside)

        nextKeyboardButton.setTitle("🌐", for: .normal)
        nextKeyboardButton.titleLabel?.font = .systemFont(ofSize: 22)
        nextKeyboardButton.addTarget(self, action: #selector(handleInputModeList(from:with:)),
                                     for: .allTouchEvents)

        openAppButton.setTitle("開啟主 App 啟動待命模式", for: .normal)
        openAppButton.isHidden = true
        openAppButton.addTarget(self, action: #selector(openMainApp), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [
            statusLabel, partialLabel, micButton, undoButton, openAppButton,
        ])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        nextKeyboardButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(nextKeyboardButton)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
            micButton.heightAnchor.constraint(equalToConstant: 64),
            nextKeyboardButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            nextKeyboardButton.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
        ])
        // 鍵盤高度
        let height = NSLayoutConstraint(item: view!, attribute: .height,
                                        relatedBy: .equal, toItem: nil,
                                        attribute: .notAnAttribute, multiplier: 1, constant: 220)
        height.priority = .defaultHigh
        view.addConstraint(height)
    }

    // MARK: - 按住說話
    @objc private func micDown() {
        guard SharedStore.engineAlive else {
            statusLabel.text = "主 App 待命模式未啟動（或已被系統回收）"
            openAppButton.isHidden = false
            return
        }
        openAppButton.isHidden = true
        undoButton.isHidden = true
        insertedTranscript = ""
        insertedRefined = ""
        // 上下文給整理模型參考
        SharedStore.saveContext(
            before: textDocumentProxy.documentContextBeforeInput ?? "",
            after: textDocumentProxy.documentContextAfterInput ?? "",
            hostAppID: nil)  // 鍵盤擴充拿不到宿主 App bundle ID
        activeSessionID = ""  // 等主 App 寫入新 session 後認領
        DarwinNotify.post(Shared.Notify.startDictation)
        statusLabel.text = "錄音中…放開結束"
        micButton.backgroundColor = .systemRed
        micButton.setTitle("🔴 錄音中，放開結束", for: .normal)
    }

    @objc private func micUp() {
        DarwinNotify.post(Shared.Notify.stopDictation)
        statusLabel.text = "辨識收尾中…"
        micButton.backgroundColor = .systemBlue
        micButton.setTitle("🎤 按住說話", for: .normal)
    }

    @objc private func undoTapped() {
        guard !insertedRefined.isEmpty else { return }
        deleteBackward(count: insertedRefined.count)
        textDocumentProxy.insertText(lastTranscriptForUndo)
        insertedRefined = ""
        undoButton.isHidden = true
        statusLabel.text = "已退回逐字稿"
    }

    @objc private func openMainApp() {
        // 鍵盤擴充無法直接開 App，走 responder chain 的 openURL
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
        // 認領本次 session
        if activeSessionID.isEmpty, s.phase == .recording {
            activeSessionID = s.sessionID
        }
        guard s.sessionID == activeSessionID || activeSessionID.isEmpty else { return }

        switch s.phase {
        case .recording:
            partialLabel.text = s.partialText
        case .finalizing:
            partialLabel.text = s.partialText
            statusLabel.text = "辨識收尾中…"
        case .transcript, .refining:
            if insertedTranscript.isEmpty, !s.transcript.isEmpty {
                textDocumentProxy.insertText(s.transcript)
                insertedTranscript = s.transcript
                lastTranscriptForUndo = s.transcript
                statusLabel.text = s.phase == .refining ? "已插入逐字稿，整理中…" : "完成"
                partialLabel.text = ""
            }
        case .refined:
            if insertedRefined.isEmpty, !s.refinedText.isEmpty {
                if !insertedTranscript.isEmpty {
                    deleteBackward(count: insertedTranscript.count)
                    insertedTranscript = ""
                }
                textDocumentProxy.insertText(s.refinedText)
                insertedRefined = s.refinedText
                undoButton.isHidden = (s.refinedText == lastTranscriptForUndo)
                statusLabel.text = "完成（已整理）"
                partialLabel.text = ""
            }
        case .error:
            // fallback：已有文字就放剪貼簿，不讓它消失
            let salvage = !s.refinedText.isEmpty ? s.refinedText : s.transcript
            if !salvage.isEmpty { UIPasteboard.general.string = salvage }
            statusLabel.text = salvage.isEmpty ? s.errorMessage : "已複製到剪貼簿，長按貼上"
            micButton.backgroundColor = .systemBlue
            micButton.setTitle("🎤 按住說話", for: .normal)
        case .idle:
            if !SharedStore.engineAlive {
                statusLabel.text = "主 App 待命模式未啟動"
                openAppButton.isHidden = false
            } else {
                statusLabel.text = "待命就緒"
                openAppButton.isHidden = true
            }
        }
    }

    private func deleteBackward(count: Int) {
        for _ in 0..<count { textDocumentProxy.deleteBackward() }
    }
}
