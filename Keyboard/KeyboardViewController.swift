import UIKit

/// 語音輸入鍵盤（Typeless 式 UI）：
/// 頂列：🌐 切換鍵盤 / ↩︎ 退回逐字稿 / 狀態 / ⌫ 刪除
/// 中間：即時 partial 文字 + 錄音波形
/// 下方：大圓麥克風鍵（按住說話）+ 空格 / 換行
/// 鍵盤擴充不能用麥克風：按住時透過 Darwin notification 通知主 App
/// （背景 audio session 待命中）錄音；逐字稿先插入，整理版回來後換上。
final class KeyboardViewController: UIInputViewController {
    private let statusLabel = UILabel()
    private let partialLabel = UILabel()
    private let micButton = UIButton(type: .system)
    private let undoButton = UIButton(type: .system)
    private let nextKeyboardButton = UIButton(type: .system)
    private let deleteButton = UIButton(type: .system)
    private let spaceButton = UIButton(type: .system)
    private let returnButton = UIButton(type: .system)
    private let openAppButton = UIButton(type: .system)
    private var waveBars: [UIView] = []
    private var waveTimer: Timer?

    private var observers: [AnyObject] = []
    private var pollTimer: Timer?
    private var activeSessionID = ""
    private var insertedTranscript = ""
    private var insertedRefined = ""
    private var lastTranscriptForUndo = ""
    private var isHolding = false

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        observers.append(DarwinNotify.observe(Shared.Notify.stateChanged) { [weak self] in
            DispatchQueue.main.async { self?.refreshFromState() }
        })
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 每次打開都是新的一次：清殘留，不認領舊 session
        activeSessionID = ""
        insertedTranscript = ""
        insertedRefined = ""
        partialLabel.text = ""
        undoButton.isHidden = true
        refreshIdleStatus()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.refreshFromState()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pollTimer?.invalidate()
        stopWave()
        if isHolding { micUp() }
    }

    // MARK: - UI
    private func buildUI() {
        view.backgroundColor = .systemBackground

        // 頂列
        nextKeyboardButton.setTitle("🌐", for: .normal)
        nextKeyboardButton.titleLabel?.font = .systemFont(ofSize: 20)
        nextKeyboardButton.addTarget(self, action: #selector(handleInputModeList(from:with:)),
                                     for: .allTouchEvents)

        undoButton.setTitle("↩︎ 逐字稿", for: .normal)
        undoButton.titleLabel?.font = .systemFont(ofSize: 14)
        undoButton.isHidden = true
        undoButton.addTarget(self, action: #selector(undoTapped), for: .touchUpInside)

        statusLabel.font = .systemFont(ofSize: 13)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 1

        deleteButton.setTitle("⌫", for: .normal)
        deleteButton.titleLabel?.font = .systemFont(ofSize: 20)
        deleteButton.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)

        let topRow = UIStackView(arrangedSubviews: [nextKeyboardButton, undoButton, statusLabel, deleteButton])
        topRow.axis = .horizontal
        topRow.spacing = 8
        topRow.alignment = .center

        // partial 文字
        partialLabel.font = .systemFont(ofSize: 16)
        partialLabel.numberOfLines = 2
        partialLabel.textAlignment = .center

        // 波形（錄音時跳動）
        let waveRow = UIStackView()
        waveRow.axis = .horizontal
        waveRow.spacing = 3
        waveRow.alignment = .center
        waveRow.distribution = .fillEqually
        for _ in 0..<24 {
            let bar = UIView()
            bar.backgroundColor = .systemBlue.withAlphaComponent(0.35)
            bar.layer.cornerRadius = 2
            bar.heightAnchor.constraint(equalToConstant: 6).isActive = true
            waveBars.append(bar)
            waveRow.addArrangedSubview(bar)
        }
        waveRow.heightAnchor.constraint(equalToConstant: 36).isActive = true

        // 大圓麥克風鍵
        micButton.setTitle("🎤", for: .normal)
        micButton.titleLabel?.font = .systemFont(ofSize: 34)
        micButton.backgroundColor = .systemBlue
        micButton.layer.cornerRadius = 36
        micButton.widthAnchor.constraint(equalToConstant: 72).isActive = true
        micButton.heightAnchor.constraint(equalToConstant: 72).isActive = true
        micButton.addTarget(self, action: #selector(micDown), for: .touchDown)
        micButton.addTarget(self, action: #selector(micUp),
                            for: [.touchUpInside, .touchUpOutside, .touchCancel])

        spaceButton.setTitle("空白", for: .normal)
        spaceButton.titleLabel?.font = .systemFont(ofSize: 15)
        spaceButton.backgroundColor = .secondarySystemBackground
        spaceButton.layer.cornerRadius = 8
        spaceButton.addTarget(self, action: #selector(spaceTapped), for: .touchUpInside)

        returnButton.setTitle("↵", for: .normal)
        returnButton.titleLabel?.font = .systemFont(ofSize: 20)
        returnButton.backgroundColor = .secondarySystemBackground
        returnButton.layer.cornerRadius = 8
        returnButton.addTarget(self, action: #selector(returnTapped), for: .touchUpInside)

        let bottomRow = UIStackView(arrangedSubviews: [spaceButton, micButton, returnButton])
        bottomRow.axis = .horizontal
        bottomRow.spacing = 16
        bottomRow.alignment = .center
        bottomRow.distribution = .fill
        spaceButton.widthAnchor.constraint(equalTo: returnButton.widthAnchor).isActive = true

        openAppButton.setTitle("開啟主 App 啟動待命模式", for: .normal)
        openAppButton.isHidden = true
        openAppButton.addTarget(self, action: #selector(openMainApp), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [topRow, partialLabel, waveRow, bottomRow, openAppButton])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
        ])
        let height = NSLayoutConstraint(item: view!, attribute: .height,
                                        relatedBy: .equal, toItem: nil,
                                        attribute: .notAnAttribute, multiplier: 1, constant: 240)
        height.priority = .defaultHigh
        view.addConstraint(height)
    }

    // MARK: - 波形動畫
    private func startWave() {
        stopWave()
        waveTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            guard let self else { return }
            for bar in self.waveBars {
                let h = CGFloat.random(in: 6...32)
                bar.constraints.first?.constant = h
                bar.backgroundColor = .systemRed.withAlphaComponent(0.75)
            }
            UIView.animate(withDuration: 0.12) { self.view.layoutIfNeeded() }
        }
    }

    private func stopWave() {
        waveTimer?.invalidate()
        waveTimer = nil
        for bar in waveBars {
            bar.constraints.first?.constant = 6
            bar.backgroundColor = .systemBlue.withAlphaComponent(0.35)
        }
    }

    // MARK: - 按鍵動作
    @objc private func micDown() {
        guard SharedStore.engineAlive else {
            statusLabel.text = "主 App 待命模式未啟動（或已被系統回收）"
            openAppButton.isHidden = false
            return
        }
        isHolding = true
        openAppButton.isHidden = true
        undoButton.isHidden = true
        insertedTranscript = ""
        insertedRefined = ""
        partialLabel.text = ""
        SharedStore.saveContext(
            before: textDocumentProxy.documentContextBeforeInput ?? "",
            after: textDocumentProxy.documentContextAfterInput ?? "",
            hostAppID: nil)
        activeSessionID = ""
        DarwinNotify.post(Shared.Notify.startDictation)
        statusLabel.text = "錄音中…放開結束"
        micButton.backgroundColor = .systemRed
        micButton.transform = CGAffineTransform(scaleX: 1.12, y: 1.12)
        startWave()
    }

    @objc private func micUp() {
        guard isHolding else { return }
        isHolding = false
        DarwinNotify.post(Shared.Notify.stopDictation)
        statusLabel.text = "辨識收尾中…"
        micButton.backgroundColor = .systemBlue
        micButton.transform = .identity
        stopWave()
    }

    @objc private func undoTapped() {
        guard !insertedRefined.isEmpty else { return }
        deleteBackward(count: insertedRefined.count)
        textDocumentProxy.insertText(lastTranscriptForUndo)
        insertedRefined = ""
        undoButton.isHidden = true
        statusLabel.text = "已退回逐字稿"
    }

    @objc private func deleteTapped() { textDocumentProxy.deleteBackward() }
    @objc private func spaceTapped() { textDocumentProxy.insertText(" ") }
    @objc private func returnTapped() { textDocumentProxy.insertText("\n") }

    private func deleteBackward(count: Int) {
        for _ in 0..<count { textDocumentProxy.deleteBackward() }
    }

    @objc private func openMainApp() {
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

    private func refreshIdleStatus() {
        if SharedStore.engineAlive {
            statusLabel.text = "待命就緒，按住麥克風說話"
            openAppButton.isHidden = true
        } else {
            statusLabel.text = "主 App 待命模式未啟動"
            openAppButton.isHidden = false
        }
    }

    // MARK: - 狀態同步（先貼後換）
    private func refreshFromState() {
        let s = SharedStore.loadState()
        if activeSessionID.isEmpty, s.phase == .recording {
            activeSessionID = s.sessionID
        }
        guard !activeSessionID.isEmpty, s.sessionID == activeSessionID else {
            if activeSessionID.isEmpty, s.phase == .idle { refreshIdleStatus() }
            return
        }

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
            let salvage = !s.refinedText.isEmpty ? s.refinedText : s.transcript
            if !salvage.isEmpty { UIPasteboard.general.string = salvage }
            statusLabel.text = salvage.isEmpty ? s.errorMessage : "已複製到剪貼簿，長按貼上"
            micButton.backgroundColor = .systemBlue
            micButton.transform = .identity
            stopWave()
        case .idle:
            refreshIdleStatus()
        }
    }
}
