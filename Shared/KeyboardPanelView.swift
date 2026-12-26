import UIKit

/// 鍵盤的整個畫面。只負責顯示與動畫，不碰文字輸入，所以主 App 的預覽也能用同一份。
final class KeyboardPanelView: UIView {
    enum Screen: Equatable {
        case needsFullAccess
        case needsStandby(String)
        case idle(String)
        case recording(seconds: Int, quiet: Bool)
        case processing(String)
        case done(String)
        case problem(String)
    }

    static let regularHeight: CGFloat = 268
    static let compactHeight: CGFloat = 206

    var onMic: (() -> Void)?
    var onOpenApp: (() -> Void)?
    var onUndo: (() -> Void)?
    var onSpace: (() -> Void)?
    var onReturn: (() -> Void)?
    var onDelete: (() -> Void)?

    let orb = MicOrbView()
    let globeKey = KeyButton(symbol: "globe", label: "下一個鍵盤", filled: false)
    private(set) var screen: Screen?

    private let brand = UIStackView()
    private let hint = UILabel()
    private let recordingHint = UILabel()
    private let steps = UILabel()
    private let standbyButton = UIButton(type: .custom)
    private let undoKey = KeyButton(symbol: "arrow.uturn.backward", label: "改回逐字稿", filled: true)
    private let spaceKey = KeyButton(symbol: "space", label: "空白", filled: true)
    private let deleteKey = KeyButton(symbol: "delete.left", label: "刪除", filled: true)
    private let returnKey = KeyButton(title: "換行", label: "換行")

    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    init() {
        super.init(frame: .zero)
        maximumContentSizeCategory = .accessibilityMedium
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func build() {
        let dot = UIView()
        dot.backgroundColor = InkPalette.seal
        dot.layer.cornerRadius = 4
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true
        let name = UILabel()
        name.text = "免拍字"
        name.font = Self.font(16, .bold, .headline)
        name.adjustsFontForContentSizeCategory = true
        name.textColor = .label
        brand.addArrangedSubview(dot)
        brand.addArrangedSubview(name)
        brand.spacing = 6
        brand.alignment = .center
        brand.isAccessibilityElement = false

        for label in [hint, recordingHint, steps] {
            label.font = Self.font(15, .regular, .subheadline)
            label.adjustsFontForContentSizeCategory = true
            label.textAlignment = .center
            label.textColor = .label
            label.numberOfLines = 2
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.75
        }
        recordingHint.alpha = 0
        steps.numberOfLines = 0
        steps.alpha = 0

        var config = UIButton.Configuration.filled()
        config.cornerStyle = .capsule
        config.baseBackgroundColor = InkPalette.body
        config.baseForegroundColor = InkPalette.glyph
        config.attributedTitle = AttributedString("開啟待命", attributes: .init([.font: Self.font(17, .semibold, .headline)]))
        standbyButton.configuration = config
        standbyButton.alpha = 0
        standbyButton.accessibilityHint = "會打開免拍字 App"
        standbyButton.addAction(UIAction { [weak self] _ in self?.onOpenApp?() }, for: .touchUpInside)

        orb.addAction(UIAction { [weak self] _ in self?.onMic?() }, for: .touchUpInside)
        undoKey.addAction(UIAction { [weak self] _ in self?.onUndo?() }, for: .touchUpInside)
        spaceKey.addAction(UIAction { [weak self] _ in self?.onSpace?() }, for: .touchUpInside)
        returnKey.addAction(UIAction { [weak self] _ in self?.onReturn?() }, for: .touchUpInside)
        deleteKey.onRepeat = { [weak self] in self?.onDelete?() }
        undoKey.alpha = 0
        undoKey.isUserInteractionEnabled = false
        undoKey.accessibilityElementsHidden = true
        globeKey.isHidden = true

        for view in [brand, orb, hint, recordingHint, steps, standbyButton,
                     undoKey, spaceKey, returnKey, deleteKey, globeKey] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            brand.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            brand.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            globeKey.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            globeKey.centerYAnchor.constraint(equalTo: brand.centerYAnchor),
            globeKey.widthAnchor.constraint(equalToConstant: 44),
            globeKey.heightAnchor.constraint(equalToConstant: 44),

            spaceKey.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            spaceKey.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            deleteKey.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            deleteKey.centerYAnchor.constraint(equalTo: spaceKey.centerYAnchor),
            returnKey.centerXAnchor.constraint(equalTo: centerXAnchor),
            returnKey.centerYAnchor.constraint(equalTo: spaceKey.centerYAnchor),
            returnKey.widthAnchor.constraint(equalToConstant: 128),
            undoKey.centerXAnchor.constraint(equalTo: spaceKey.centerXAnchor),
            undoKey.bottomAnchor.constraint(equalTo: spaceKey.topAnchor, constant: -10),

            orb.centerXAnchor.constraint(equalTo: centerXAnchor),
            orb.widthAnchor.constraint(equalToConstant: 200),
            orb.topAnchor.constraint(equalTo: topAnchor, constant: 26),
            orb.bottomAnchor.constraint(equalTo: spaceKey.topAnchor, constant: 8),
            hint.centerXAnchor.constraint(equalTo: centerXAnchor),
            hint.bottomAnchor.constraint(equalTo: orb.centerYAnchor, constant: -40),
            hint.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            recordingHint.centerXAnchor.constraint(equalTo: centerXAnchor),
            recordingHint.centerYAnchor.constraint(equalTo: spaceKey.centerYAnchor, constant: 6),
            recordingHint.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            standbyButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            standbyButton.centerYAnchor.constraint(equalTo: orb.centerYAnchor),
            standbyButton.widthAnchor.constraint(greaterThanOrEqualToConstant: MicOrbView.pillSize.width),
            standbyButton.heightAnchor.constraint(equalToConstant: MicOrbView.pillSize.height),
            steps.centerXAnchor.constraint(equalTo: centerXAnchor),
            steps.centerYAnchor.constraint(equalTo: orb.centerYAnchor, constant: 4),
            steps.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
        for key in [spaceKey, deleteKey, undoKey] {
            key.widthAnchor.constraint(equalToConstant: 48).isActive = true
            key.heightAnchor.constraint(equalToConstant: 48).isActive = true
        }
        returnKey.heightAnchor.constraint(equalToConstant: 48).isActive = true
    }

    private static func font(_ size: CGFloat, _ weight: UIFont.Weight, _ style: UIFont.TextStyle) -> UIFont {
        UIFontMetrics(forTextStyle: style).scaledFont(for: .monospacedDigitSystemFont(ofSize: size, weight: weight))
    }

    // MARK: - 顯示

    func render(_ new: Screen, animated: Bool = true) {
        guard new != screen else { return }
        let old = screen
        screen = new

        var orbMode = MicOrbView.Mode.idle
        var hintText = ""
        var recording = false
        var needsStandby = false
        switch new {
        case .needsFullAccess:
            steps.text = "還差一步：打開「允許完整取用」\n設定 › 一般 › 鍵盤 › 鍵盤 › 免拍字鍵盤"
        case .needsStandby(let text):
            needsStandby = true
            hintText = text
        case .idle(let text), .problem(let text):
            hintText = text
        case .recording(let seconds, let quiet):
            recording = true
            orbMode = .recording
            let time = String(format: "%d:%02d", seconds / 60, seconds % 60)
            recordingHint.text = quiet ? "沒收到聲音，靠近一點說" : "\(time)　再點一下結束"
        case .processing(let text):
            orbMode = .processing
            hintText = text
        case .done(let text):
            orbMode = .done
            hintText = text
        }

        // 每秒更新時間不需要重跑整段轉場
        if case .recording = old, recording { return }

        let showsOrb = new != .needsFullAccess && !needsStandby
        orb.setMode(orbMode, animated: animated)
        orb.isUserInteractionEnabled = showsOrb
        orb.accessibilityElementsHidden = !showsOrb
        orb.isAccessibilityElement = showsOrb
        standbyButton.isUserInteractionEnabled = needsStandby
        for view in controls { view.isUserInteractionEnabled = !recording }

        if !hintText.isEmpty, hint.text != hintText {
            if animated, hint.alpha > 0 {
                UIView.transition(with: hint, duration: 0.2, options: .transitionCrossDissolve) {
                    self.hint.text = hintText
                }
            } else {
                hint.text = hintText
            }
        }

        let changes = {
            self.orb.alpha = showsOrb ? 1 : 0
            self.standbyButton.alpha = needsStandby ? 1 : 0
            self.steps.alpha = new == .needsFullAccess ? 1 : 0
            self.hint.alpha = hintText.isEmpty ? 0 : 1
            self.brand.alpha = recording ? 0 : 1
            for view in self.controls {
                view.alpha = recording ? 0 : 1
                // 周圍按鍵往下讓開，把畫面留給麥克風
                view.transform = recording && !self.reduceMotion
                    ? CGAffineTransform(translationX: 0, y: 10).scaledBy(x: 0.94, y: 0.94) : .identity
            }
            self.applyUndo(visible: self.showsUndo && !recording)
        }
        if animated {
            UIView.animate(withDuration: recording ? 0.22 : 0.45, delay: recording ? 0 : 0.06,
                           usingSpringWithDamping: recording ? 1 : 0.82, initialSpringVelocity: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction], animations: changes)
        } else {
            changes()
        }
        // 和「換行」同一個位置，錯開進出才不會疊字
        UIView.animate(withDuration: animated ? 0.12 : 0, delay: animated && recording ? 0.16 : 0,
                       options: .beginFromCurrentState) {
            self.recordingHint.alpha = recording ? 1 : 0
        }
        if !hintText.isEmpty, animated { UIAccessibility.post(notification: .announcement, argument: hintText) }
    }

    private var controls: [UIView] { [spaceKey, returnKey, deleteKey] }

    var showsUndo = false {
        didSet {
            guard showsUndo != oldValue else { return }
            if showsUndo, !reduceMotion { undoKey.transform = CGAffineTransform(scaleX: 0.5, y: 0.5) }
            UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.68, initialSpringVelocity: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.applyUndo(visible: self.showsUndo)
            }
        }
    }

    private func applyUndo(visible: Bool) {
        undoKey.alpha = visible ? 1 : 0
        undoKey.transform = visible || reduceMotion ? .identity : CGAffineTransform(scaleX: 0.5, y: 0.5)
        undoKey.isUserInteractionEnabled = visible
        undoKey.accessibilityElementsHidden = !visible
    }

    var returnTitle: String = "換行" {
        didSet { if returnTitle != oldValue { returnKey.setKeyTitle(returnTitle) } }
    }
}

/// 圓形或膠囊鍵：按下立即縮一下，放開彈回。刪除鍵長按會連續觸發。
final class KeyButton: UIButton {
    /// 設定後改為「按下就觸發、按住連發」。
    var onRepeat: (() -> Void)?
    private var repeatTimer: Timer?

    private static let fill = UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(white: 1, alpha: 0.16) : UIColor(white: 1, alpha: 0.92) }

    init(symbol: String? = nil, title: String? = nil, label: String, filled: Bool = true) {
        super.init(frame: .zero)
        var config = UIButton.Configuration.plain()
        config.cornerStyle = .capsule
        config.baseForegroundColor = .label
        config.contentInsets = .zero
        if let symbol {
            config.image = UIImage(systemName: symbol)
            config.preferredSymbolConfigurationForImage = .init(pointSize: 18, weight: .medium)
        }
        config.background.backgroundColor = filled ? Self.fill : .clear
        configuration = config
        if let title { setKeyTitle(title) }
        accessibilityLabel = label
        addTarget(self, action: #selector(down), for: .touchDown)
        addTarget(self, action: #selector(up), for: [.touchUpInside, .touchUpOutside, .touchCancel])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setKeyTitle(_ title: String) {
        let font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17, weight: .medium))
        configuration?.attributedTitle = AttributedString(title, attributes: .init([.font: font]))
        accessibilityLabel = title
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue, alpha > 0, !UIAccessibility.isReduceMotionEnabled else { return }
            UIView.animate(withDuration: isHighlighted ? 0.1 : 0.4, delay: 0, usingSpringWithDamping: 0.6,
                           initialSpringVelocity: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.9, y: 0.9) : .identity
            }
        }
    }

    @objc private func down() {
        guard onRepeat != nil else { return }
        onRepeat?()
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: false) { [weak self] _ in
            self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { [weak self] _ in
                self?.onRepeat?()
            }
        }
    }

    @objc private func up() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { up() }
    }

    /// VoiceOver 點兩下不會送出 touchDown，要自己觸發。
    override func accessibilityActivate() -> Bool {
        if let onRepeat { onRepeat(); return true }
        return super.accessibilityActivate()
    }
}
