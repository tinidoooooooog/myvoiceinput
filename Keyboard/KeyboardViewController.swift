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
    private let waveRow = UIStackView()
    private var waveTimer: Timer?
    private let pulseLayer = CAShapeLayer()

    private var observers: [AnyObject] = []
    private var pollTimer: Timer?
    private var activeSessionID = ""
    private var insertedTranscript = ""
    private var insertedPartial = ""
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
        insertedPartial = ""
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
        // 與系統鍵盤同色，整片貼合（含圓角區），不像貼上去的長方形
        view.backgroundColor = UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1)
            : UIColor(red: 0.82, green: 0.84, blue: 0.87, alpha: 1) }

        // 頂列

        undoButton.setTitle("↩︎ 逐字稿", for: .normal)
        undoButton.setTitleColor(.secondaryLabel, for: .normal)
        undoButton.titleLabel?.font = .systemFont(ofSize: 14)
        undoButton.isHidden = true
        undoButton.addTarget(self, action: #selector(undoTapped), for: .touchUpInside)

        statusLabel.font = .systemFont(ofSize: 13)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 1

        deleteButton.setTitle("⌫", for: .normal)
        deleteButton.setTitleColor(.secondaryLabel, for: .normal)
        deleteButton.titleLabel?.font = .systemFont(ofSize: 20)
        deleteButton.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)

        let topRow = UIStackView(arrangedSubviews: [undoButton, statusLabel, deleteButton])
        topRow.axis = .horizontal
        topRow.spacing = 8
        topRow.alignment = .center

        // partial 文字
        partialLabel.font = .systemFont(ofSize: 16)
        partialLabel.numberOfLines = 2
        partialLabel.font = .systemFont(ofSize: 16)
        partialLabel.textAlignment = .center

        // 波形（錄音時跳動）
        // waveRow 為屬性，待命隱藏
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
        waveRow.alpha = 0

        // 大圓麥克風鍵
        micButton.setImage(Self.micIcon(), for: .normal)
        micButton.tintColor = .white
        micButton.backgroundColor = UIColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1)
        micButton.tintColor = UIColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 1)
        micButton.layer.shadowColor = UIColor.black.cgColor
        micButton.layer.shadowOpacity = 0.22
        micButton.layer.shadowRadius = 14
        micButton.layer.shadowOffset = CGSize(width: 0, height: 6)
        micButton.layer.cornerRadius = 36
        micButton.widthAnchor.constraint(equalToConstant: 72).isActive = true
        micButton.heightAnchor.constraint(equalToConstant: 72).isActive = true
        micButton.addTarget(self, action: #selector(micTapped), for: .touchUpInside)

        spaceButton.setTitle("空白", for: .normal)
        spaceButton.setTitleColor(.label, for: .normal)
        spaceButton.titleLabel?.font = .systemFont(ofSize: 15)
        spaceButton.backgroundColor = .secondarySystemBackground
        spaceButton.layer.cornerRadius = 12
        spaceButton.addTarget(self, action: #selector(spaceTapped), for: .touchUpInside)

        returnButton.setTitle("↵", for: .normal)
        returnButton.setTitleColor(.label, for: .normal)
        returnButton.titleLabel?.font = .systemFont(ofSize: 20)
        returnButton.backgroundColor = .secondarySystemBackground
        returnButton.layer.cornerRadius = 12
        returnButton.addTarget(self, action: #selector(returnTapped), for: .touchUpInside)

        let bottomRow = UIStackView(arrangedSubviews: [spaceButton, micButton, returnButton])
        bottomRow.axis = .horizontal
        bottomRow.spacing = 16
        bottomRow.alignment = .center
        bottomRow.distribution = .fill
        spaceButton.widthAnchor.constraint(equalTo: returnButton.widthAnchor).isActive = true
        spaceButton.heightAnchor.constraint(equalToConstant: 52).isActive = true
        returnButton.heightAnchor.constraint(equalToConstant: 52).isActive = true

        openAppButton.setTitle("開啟主 App 啟動待命模式", for: .normal)
        openAppButton.setTitleColor(.systemBlue, for: .normal)
        openAppButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        openAppButton.isHidden = true
        openAppButton.addTarget(self, action: #selector(openMainApp), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [topRow, partialLabel, waveRow, bottomRow, openAppButton])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
        ])
        // 麥克風脈衝光圈（錄音時擴散）
        pulseLayer.path = UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: 72, height: 72)).cgPath
        pulseLayer.fillColor = UIColor.systemRed.withAlphaComponent(0.35).cgColor
        pulseLayer.opacity = 0
        micButton.layer.insertSublayer(pulseLayer, at: 0)

        let height = NSLayoutConstraint(item: view!, attribute: .height,
                                        relatedBy: .equal, toItem: nil,
                                        attribute: .notAnAttribute, multiplier: 1, constant: 196)
        height.priority = .defaultHigh
        view.addConstraint(height)
    }

    // MARK: - 波形動畫
    private func startWave() {
        stopWave()
        UIView.animate(withDuration: 0.3) { self.waveRow.alpha = 1 }
        waveTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            guard let self else { return }
            for bar in self.waveBars {
                let h = CGFloat.random(in: 6...32)
                bar.constraints.first?.constant = h
                bar.backgroundColor = .systemRed.withAlphaComponent(0.75)
            }
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseInOut]) { self.view.layoutIfNeeded() }
        }
    }

    private func stopWave() {
        UIView.animate(withDuration: 0.3) { self.waveRow.alpha = 0 }
        waveTimer?.invalidate()
        waveTimer = nil
        for bar in waveBars {
            bar.constraints.first?.constant = 6
            bar.backgroundColor = .systemBlue.withAlphaComponent(0.35)
        }
    }

    private func startPulse() {
        pulseLayer.removeAllAnimations()
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.0; scale.toValue = 1.55
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.5; fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 1.4
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        pulseLayer.add(group, forKey: "pulse")
    }

    private func stopPulse() {
        pulseLayer.removeAllAnimations()
        pulseLayer.opacity = 0
    }

    // MARK: - 按鍵動作
    @objc private func micTapped() {
        if isHolding { micUp() } else { micDown() }
    }

    private func micDown() {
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
        insertedPartial = ""
        partialLabel.text = ""
        SharedStore.saveContext(
            before: textDocumentProxy.documentContextBeforeInput ?? "",
            after: textDocumentProxy.documentContextAfterInput ?? "",
            hostAppID: nil)
        activeSessionID = ""
        DarwinNotify.post(Shared.Notify.startDictation)
        statusLabel.text = "錄音中…再點一次結束"
        micButton.backgroundColor = UIColor(red: 0.92, green: 0.26, blue: 0.28, alpha: 1)
        micButton.tintColor = .white
        UIView.animate(withDuration: 0.35, delay: 0,
                       usingSpringWithDamping: 0.55, initialSpringVelocity: 0.8) {
            self.micButton.transform = CGAffineTransform(scaleX: 1.12, y: 1.12)
        }
        startPulse()
        startWave()
    }

    private func micUp() {
        guard isHolding else { return }
        isHolding = false
        DarwinNotify.post(Shared.Notify.stopDictation)
        statusLabel.text = "辨識收尾中…"
        micButton.backgroundColor = UIColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1)
        micButton.tintColor = UIColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 1)
        UIView.animate(withDuration: 0.35, delay: 0,
                       usingSpringWithDamping: 0.6, initialSpringVelocity: 0.6) {
            self.micButton.transform = .identity
        }
        stopPulse()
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
            statusLabel.text = "待命就緒，點麥克風開始說話"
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
        case .recording, .finalizing:
            // 即時逐字輸入：字幕直接寫進輸入框，新字往後加、修正就刪舊換新
            if s.partialText != insertedPartial {
                let common = zip(insertedPartial, s.partialText).prefix(while: { $0 == $1 }).count
                deleteBackward(count: insertedPartial.count - common)
                let suffix = String(s.partialText.dropFirst(common))
                if !suffix.isEmpty { textDocumentProxy.insertText(suffix) }
                insertedPartial = s.partialText
            }
            partialLabel.text = ""
            if s.phase == .finalizing { statusLabel.text = "辨識收尾中…" }
        case .finalizing:
            partialLabel.text = s.partialText
            statusLabel.text = "辨識收尾中…"
        case .transcript, .refining:
            if insertedTranscript.isEmpty, !s.transcript.isEmpty {
                if !insertedPartial.isEmpty {
                    deleteBackward(count: insertedPartial.count)
                    insertedPartial = ""
                }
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
            micButton.backgroundColor = UIColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1)
        micButton.tintColor = UIColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 1)
            micButton.transform = .identity
            stopWave()
        case .idle:
            refreshIdleStatus()
        }
    }
}


extension KeyboardViewController {
    /// 自繪麥克風圖示（不用系統預設圖示）：膠囊麥頭＋U 型支架＋底座
    static func micIcon() -> UIImage {
        let size = CGSize(width: 34, height: 34)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let c = ctx.cgContext
            c.setFillColor(UIColor.white.cgColor)
            c.setStrokeColor(UIColor.white.cgColor)
            // 麥頭膠囊
            let head = UIBezierPath(roundedRect: CGRect(x: 12.5, y: 2, width: 9, height: 16),
                                    cornerRadius: 4.5)
            head.fill()
            // 麥頭橫紋
            c.setStrokeColor(UIColor.black.withAlphaComponent(0.25).cgColor)
            c.setLineWidth(1.2)
            for y in [7.0, 10.5, 14.0] {
                c.move(to: CGPoint(x: 14, y: y)); c.addLine(to: CGPoint(x: 20, y: y)); c.strokePath()
            }
            // U 型支架
            c.setStrokeColor(UIColor.white.cgColor)
            c.setLineWidth(2.6)
            c.setLineCap(.round)
            let arc = UIBezierPath(arcCenter: CGPoint(x: 17, y: 15), radius: 9,
                                   startAngle: 0, endAngle: .pi, clockwise: true)
            arc.stroke()
            // 支柱與底座
            c.move(to: CGPoint(x: 17, y: 24)); c.addLine(to: CGPoint(x: 17, y: 29)); c.strokePath()
            c.setLineWidth(3)
            c.move(to: CGPoint(x: 11, y: 31)); c.addLine(to: CGPoint(x: 23, y: 31)); c.strokePath()
        }.withRenderingMode(.alwaysTemplate)
    }
}
