import UIKit

/// 鍵盤的整個畫面。只負責顯示、動畫和手勢，不碰文字輸入，所以主 App 的預覽也能用同一份。
final class KeyboardPanelView: UIView {
    enum Screen: Equatable {
        case needsFullAccess
        case needsStandby(String)   // 原因只用念的
        case idle(String)           // 空字串就是只有麥克風
        case opening                // 正在開麥克風
        case recording(quiet: Bool)
        case processing
        case done(String)           // 只用念的
        case problem(String)
    }

    static let regularHeight: CGFloat = 268
    static let compactHeight: CGFloat = 206

    var onMic: (() -> Void)?
    var onOpenApp: (() -> Void)?
    var onUndo: (() -> Void)?
    var onPutBack: (() -> Void)?
    var onType: ((String) -> Void)?
    /// true 是和上一下同一輪：連點或按住
    var onDelete: ((Bool) -> Void)?
    var onEraseAll: (() -> Void)?

    let talk = TalkView()
    let globeKey = KeyButton(.icon(.globe), label: "下一個鍵盤")
    private(set) var screen: Screen?

    private let undoKey = KeyButton(.icon(.undo), label: "復原")
    private let commaKey = KeyButton(.mark("，"), label: "逗號")
    private let stopKey = KeyButton(.mark("。"), label: "句號")
    private let questionKey = KeyButton(.mark("？"), label: "問號")
    private let returnKey = KeyButton(.icon(.newline), label: "換行")
    private let deleteKey = KeyButton(.icon(.delete), label: "刪除")
    private let putBackButton = UIButton(type: .custom)
    private let title = UILabel()
    private let note = UILabel()

    init() {
        super.init(frame: .zero)
        maximumContentSizeCategory = .accessibilityMedium
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var keys: [KeyButton] { [globeKey, undoKey, commaKey, stopKey, questionKey, returnKey, deleteKey] }

    private func build() {
        for (label, size, weight) in [(title, 24.0, UIFont.Weight.semibold), (note, 18.0, .medium)] {
            label.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: size, weight: weight))
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            label.textAlignment = .center
            label.isUserInteractionEnabled = false
            label.isAccessibilityElement = false   // 內容由說話鍵一起唸
        }

        var config = UIButton.Configuration.filled()
        config.background.cornerRadius = 12
        config.cornerStyle = .fixed
        config.baseBackgroundColor = Palette.paleYellow
        config.baseForegroundColor = Palette.ink
        config.contentInsets = .init(top: 0, leading: 15, bottom: 0, trailing: 15)
        config.titleTextAttributesTransformer = .init {
            var new = $0
            new.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 18, weight: .semibold), maximumPointSize: 24)
            return new
        }
        config.title = "放回逐字稿"
        putBackButton.configuration = config
        putBackButton.isHidden = true
        putBackButton.addAction(UIAction { [weak self] _ in self?.press { $0.onPutBack?() } }, for: .touchUpInside)

        talk.onTap = { [weak self] in
            self?.press { if case .needsStandby = $0.screen { $0.onOpenApp?() } else { $0.onMic?() } }
        }
        talk.onCovered = { [weak self] covered in
            // 蓋滿之後才收，圓角邊緣才不會露出下面的白色
            guard let self else { return }
            for key in self.keys where key !== self.globeKey || self.showsGlobe { key.isHidden = covered }
        }
        undoKey.onPress = { [weak self] in self?.press { $0.onUndo?() } }
        commaKey.onPress = { [weak self] in self?.press { $0.onType?("，") } }
        stopKey.onPress = { [weak self] in self?.press { $0.onType?("。") } }
        questionKey.onPress = { [weak self] in self?.press { $0.onType?("？") } }
        returnKey.onPress = { [weak self] in self?.press { $0.onType?("\n") } }
        deleteKey.onPress = { [weak self] in self?.deletePressed(held: false) }
        deleteKey.onHold = { [weak self] in self?.deletePressed(held: true) }
        deleteKey.onRelease = { [weak self] in self?.deleteReleased() }
        deleteKey.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "全部刪除") { [weak self] _ in
            self?.press { $0.onEraseAll?() }
            return true
        }]
        undoKey.isEnabled = false
        globeKey.isHidden = true

        keys.forEach(addSubview)
        for view in [talk, title, note, putBackButton] { addSubview(view) }
    }

    var showsGlobe = false {
        didSet { globeKey.isHidden = !showsGlobe; setNeedsLayout() }
    }

    // MARK: - 刪除：點一下一字、按住連刪、剛好兩下全刪

    static let doubleTapGap = 0.32, eraseDelay = 0.26
    private var deleteTaps = 0
    private var lastDelete: TimeInterval = 0
    private var eraseTimer: Timer?

    private func deletePressed(held: Bool) {
        eraseTimer?.invalidate()
        let now = ProcessInfo.processInfo.systemUptime
        let continuing = held || now - lastDelete <= Self.doubleTapGap
        lastDelete = now
        // 按住過的那一輪不算連點，放開後再補兩下也不會全刪
        deleteTaps = held ? 10 : continuing ? deleteTaps + 1 : 1
        onDelete?(continuing)
    }

    private func deleteReleased() {
        guard deleteTaps == 2 else { return }
        eraseTimer?.invalidate()
        eraseTimer = Timer.scheduledTimer(withTimeInterval: Self.eraseDelay, repeats: false) { [weak self] _ in
            self?.deleteTaps = 0
            self?.onEraseAll?()
        }
    }

    /// 按了別的鍵，剛才的連點就不算了。
    private func press(_ action: (KeyboardPanelView) -> Void) {
        eraseTimer?.invalidate()
        deleteTaps = 10
        lastDelete = 0
        action(self)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { eraseTimer?.invalidate() }
    }

    // MARK: - 位置

    override func layoutSubviews() {
        super.layoutSubviews()
        let compact = bounds.height < 240
        let keyHeight: CGFloat = compact ? 46 : 54
        let area = bounds.inset(by: UIEdgeInsets(top: 8, left: 8 + safeAreaInsets.left, bottom: 8, right: 8 + safeAreaInsets.right))
        guard area.width > 0, area.height > keyHeight else { return }

        talk.frame = CGRect(x: area.minX, y: area.minY, width: area.width, height: area.height - keyHeight - 8)
        talk.inkRect = CGRect(origin: .zero, size: area.size)

        // 有地球鍵時一排七顆，寬度平均一點，小螢幕上每顆仍有 44 點
        let row: [(KeyButton, CGFloat)] = showsGlobe
            ? [(globeKey, 1), (undoKey, 1), (commaKey, 1), (stopKey, 1), (questionKey, 1), (returnKey, area.width < 330 ? 1 : 1.25), (deleteKey, 1)]
            : [(undoKey, 1.12), (commaKey, 1), (stopKey, 1), (questionKey, 1), (returnKey, 1.25), (deleteKey, 1.12)]
        let gap: CGFloat = 6
        let unit = (area.width - gap * CGFloat(row.count - 1)) / row.reduce(0) { $0 + $1.1 }
        var x = area.minX
        for (key, weight) in row {
            key.frame = CGRect(x: x, y: area.maxY - keyHeight, width: unit * weight, height: keyHeight)
            x += unit * weight + gap
        }

        let button = putBackButton.sizeThatFits(CGSize(width: area.width, height: 44))
        putBackButton.frame = CGRect(x: talk.frame.maxX - 8 - button.width, y: talk.frame.minY + 8, width: button.width, height: 44)
        layoutTexts()
    }

    private func layoutTexts() {
        let box = talk.frame.insetBy(dx: 14, dy: 10)
        guard box.width > 0 else { return }
        func size(_ label: UILabel) -> CGSize {
            (label.text ?? "").isEmpty ? .zero : label.sizeThatFits(CGSize(width: box.width, height: .greatestFiniteMagnitude))
        }
        let titleSize = size(title), noteSize = size(note)
        guard !covers else {
            // 聲波還在動，提醒放左上角
            note.frame = CGRect(origin: CGPoint(x: talk.frame.minX + 18, y: talk.frame.minY + 16), size: noteSize)
            return
        }
        let gap: CGFloat = titleSize.height > 0 && noteSize.height > 0 ? 8 : 0
        let height = min(titleSize.height + gap + noteSize.height, box.height)
        talk.captionHeight = screen == .needsFullAccess ? 0 : height
        talk.layoutIfNeeded()
        // 和麥克風一起置中；沒有麥克風的引導就自己置中
        let top = screen == .needsFullAccess ? box.midY - height / 2 : talk.frame.minY + talk.captionTop
        title.frame = CGRect(x: box.minX, y: top, width: box.width, height: titleSize.height)
        note.frame = CGRect(x: box.minX, y: top + titleSize.height + gap, width: box.width, height: noteSize.height)
    }

    // MARK: - 顯示

    private var covers: Bool {
        switch screen {
        case .opening, .recording, .processing: return true
        default: return false
        }
    }

    func render(_ new: Screen, animated: Bool = true) {
        guard new != screen else { return }
        let old = screen
        screen = new

        var mode = TalkView.Mode.idle
        var titleText = "", noteText = "", spoken = ""
        switch new {
        case .needsFullAccess:
            mode = .plain
            titleText = "打開「允許完整取用」才能說話"
            noteText = "設定 › 一般 › 鍵盤 › 鍵盤 › 免拍字鍵盤"
        case .needsStandby(let reason):
            mode = .blocked
            titleText = "開啟待命"
            spoken = reason
        case .idle(let text), .problem(let text):
            noteText = text
            spoken = text
        case .opening:
            mode = .recording
            spoken = "聆聽中"
            showOpeningNoteLater()
        case .recording(let quiet):
            mode = .recording
            noteText = quiet ? "沒收到聲音，靠近一點說" : ""
            spoken = quiet ? noteText : ""
            if case .opening = old {} else if case .recording = old {} else { spoken = "聆聽中" }
        case .processing:
            mode = .processing
            spoken = "整理中"
        case .done(let text):
            spoken = text
        }

        title.text = titleText
        note.text = noteText
        title.textColor = Palette.text
        note.textColor = covers ? Palette.yellow : mode == .plain ? Palette.text : Palette.ink
        note.textAlignment = covers ? .left : .center
        layoutTexts()
        talk.setMode(mode, animated: animated)
        for key in keys { key.accessibilityElementsHidden = covers }
        talk.describe()
        switch mode {
        case .blocked:
            talk.accessibilityLabel = titleText
            talk.accessibilityValue = spoken
            talk.accessibilityHint = "會打開免拍字 App"
        case .plain:
            talk.accessibilityLabel = titleText
            talk.accessibilityValue = noteText
            talk.accessibilityHint = nil
        default:
            if !noteText.isEmpty { talk.accessibilityValue = noteText }
            talk.accessibilityHint = nil
        }

        if animated {
            // 文字等黑色縮回去才淡入，不會壓在黑底上
            let wait = !covers && talk.isInkMoving ? TalkView.shrinkTime * 0.6 : 0
            for label in [title, note] {
                label.alpha = 0
                UIView.animate(withDuration: 0.18, delay: wait, options: [.beginFromCurrentState]) { label.alpha = 1 }
            }
            if !spoken.isEmpty { announce(spoken) }
        }
    }

    /// 平常不到半秒就開好，不必閃一下字；真的久了才說在等什麼。
    private func showOpeningNoteLater() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self, self.screen == .opening else { return }
            self.note.text = "正在開麥克風"
            self.layoutTexts()
        }
    }

    func announce(_ text: String) {
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    func debug(_ text: String) { undoKey.accessibilityValue = text } // TEMP

    var canUndo = false {
        didSet { if canUndo != oldValue { undoKey.isEnabled = canUndo; undoKey.isHot = canUndo } }
    }

    /// 剛拿掉整句時，右上角可以放回逐字稿。
    var canPutBack = false {
        didSet {
            guard canPutBack != oldValue else { return }
            putBackButton.isHidden = !canPutBack
        }
    }

    /// 空字串是一般換行，用圖示；送出、搜尋這些動作用文字。
    var returnTitle = "" {
        didSet {
            guard returnTitle != oldValue else { return }
            returnKey.show(returnTitle.isEmpty ? .icon(.newline) : .word(returnTitle), label: returnTitle.isEmpty ? "換行" : returnTitle)
        }
    }
}

/// 下排的按鍵。手指碰到就算，按住可以連發。
final class KeyButton: UIControl {
    enum Icon { case undo, newline, delete, globe }
    enum Face { case icon(Icon), mark(String), word(String) }

    var onPress: (() -> Void)?
    /// 按住之後每 0.07 秒一次；沒設定就不連發
    var onHold: (() -> Void)?
    var onRelease: (() -> Void)?

    private let picture = UIImageView()
    private let text = UILabel()
    private var holdTimer: Timer?

    init(_ face: Face, label: String) {
        super.init(frame: .zero)
        layer.cornerRadius = 11
        isAccessibilityElement = true
        accessibilityTraits = .keyboardKey
        picture.contentMode = .center
        text.textAlignment = .center
        text.adjustsFontForContentSizeCategory = true
        text.adjustsFontSizeToFitWidth = true
        text.minimumScaleFactor = 0.6
        text.baselineAdjustment = .alignCenters
        addSubview(picture)
        addSubview(text)
        show(face, label: label)
        paint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ face: Face, label: String) {
        accessibilityLabel = label
        picture.image = nil
        text.text = nil
        switch face {
        case .icon(let icon):
            picture.image = Self.image(icon)
        case .mark(let mark):
            // 指定台灣的字型，標點才會在正中間；系統語言是英文時預設不是這套
            let font = UIFont(name: "PingFangTC-Semibold", size: 29) ?? .systemFont(ofSize: 29, weight: .bold)
            text.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: font, maximumPointSize: 38)
            text.text = mark
        case .word(let word):
            text.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 19, weight: .semibold), maximumPointSize: 26)
            text.text = word
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        picture.frame = bounds
        text.frame = bounds.insetBy(dx: 2, dy: 0)
    }

    /// 觸控範圍補滿按鍵之間的空隙，小螢幕也有 44 點。
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -3, dy: -4).contains(point)
    }

    // MARK: 顏色

    /// 復原能用的時候是黃色
    var isHot = false { didSet { paint() } }
    override var isEnabled: Bool { didSet { paint() } }
    override var isHighlighted: Bool { didSet { paint() } }

    private func paint() {
        backgroundColor = isHot ? Palette.yellow : Palette.key
        let color = isHot ? Palette.ink : Palette.text
        picture.tintColor = color
        text.textColor = color
        alpha = !isEnabled ? 0.32 : isHighlighted ? 0.55 : 1
        accessibilityTraits = isEnabled ? .keyboardKey : [.keyboardKey, .notEnabled]
    }

    // MARK: 觸控

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        onPress?()
        if onHold != nil {
            holdTimer?.invalidate()
            holdTimer = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: false) { [weak self] _ in
                self?.onHold?()
                self?.holdTimer = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { [weak self] _ in self?.onHold?() }
            }
        }
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        stopHolding()
        onRelease?()
    }

    override func cancelTracking(with event: UIEvent?) { stopHolding() }

    private func stopHolding() {
        holdTimer?.invalidate()
        holdTimer = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopHolding() }
    }

    override func accessibilityActivate() -> Bool {
        guard isEnabled, let onPress else { return super.accessibilityActivate() }
        onPress()
        return true
    }

    // MARK: 圖示

    private static func image(_ icon: Icon) -> UIImage {
        var size = CGSize(width: 26, height: 26), width: CGFloat = 1.7
        let path = UIBezierPath()
        func line(_ points: (CGFloat, CGFloat)...) {
            for (i, p) in points.enumerated() {
                i == 0 ? path.move(to: CGPoint(x: p.0, y: p.1)) : path.addLine(to: CGPoint(x: p.0, y: p.1))
            }
        }
        func arc(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ from: CGFloat, _ to: CGFloat) {
            path.addArc(withCenter: CGPoint(x: x, y: y), radius: r, startAngle: from * .pi / 180, endAngle: to * .pi / 180, clockwise: true)
        }
        switch icon {
        case .undo:
            (size, width) = (CGSize(width: 26, height: 24), 2.2)
            line((9, 4), (3.5, 9.5), (9, 15))
            line((4, 9.5), (15, 9.5))
            arc(15, 15.5, 6, -90, 90)
            path.addLine(to: CGPoint(x: 11, y: 21.5))
        case .newline:
            (size, width) = (CGSize(width: 26, height: 22), 2)
            line((21.5, 4), (21.5, 9.5))
            arc(17.5, 9.5, 4, 0, 90)
            path.addLine(to: CGPoint(x: 4.5, y: 13.5))
            line((9.5, 8), (4, 13.5), (9.5, 19))
        case .delete:
            (size, width) = (CGSize(width: 26, height: 20), 1.7)
            line((8.5, 2.5), (23, 2.5))
            arc(23, 4, 1.5, -90, 0)
            path.addLine(to: CGPoint(x: 24.5, y: 16))
            arc(23, 16, 1.5, 0, 90)
            path.addLine(to: CGPoint(x: 8.5, y: 17.5))
            path.addLine(to: CGPoint(x: 1.5, y: 10))
            path.close()
            line((12.5, 7), (18.5, 13))
            line((18.5, 7), (12.5, 13))
        case .globe:
            (size, width) = (CGSize(width: 26, height: 26), 1.7)
            path.append(UIBezierPath(ovalIn: CGRect(x: 3, y: 3, width: 20, height: 20)))
            line((3, 13), (23, 13))
            path.move(to: CGPoint(x: 13, y: 3))
            path.addCurve(to: CGPoint(x: 13, y: 23), controlPoint1: CGPoint(x: 19, y: 9), controlPoint2: CGPoint(x: 19, y: 17))
            path.addCurve(to: CGPoint(x: 13, y: 3), controlPoint1: CGPoint(x: 7, y: 17), controlPoint2: CGPoint(x: 7, y: 9))
        }
        // 示意圖的圖示是 32 點寬
        let scale: CGFloat = 32 / 26
        return UIGraphicsImageRenderer(size: CGSize(width: size.width * scale, height: size.height * scale)).image { context in
            context.cgContext.scaleBy(x: scale, y: scale)
            path.lineWidth = width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            UIColor.black.setStroke()
            path.stroke()
        }.withRenderingMode(.alwaysTemplate)
    }
}
