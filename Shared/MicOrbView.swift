import UIKit

/// 全 App 共用的墨色與印泥紅（取自 App 圖示的毛筆麥克風與紅印）。
enum InkPalette {
    static let body = UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.95, green: 0.945, blue: 0.937, alpha: 1)
        : UIColor(red: 0.11, green: 0.10, blue: 0.105, alpha: 1) }
    static let glyph = UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.11, green: 0.10, blue: 0.105, alpha: 1)
        : UIColor(red: 0.965, green: 0.96, blue: 0.95, alpha: 1) }
    static let seal = UIColor(red: 0.80, green: 0.16, blue: 0.13, alpha: 1)
}

/// 麥克風鍵：待命是膠囊，錄音時縮成圓，七個點隨真實音量長成波形，完成時蓋上紅印。
/// 所有形變都由彈簧驅動，中途改變狀態會從目前形狀接續，不會跳。
final class MicOrbView: UIControl {
    enum Mode { case idle, recording, processing, done, disabled }

    static let pillSize = CGSize(width: 148, height: 60)
    private static let circle: CGFloat = 112
    private static let barCount = 7

    private(set) var mode: Mode = .idle
    /// 回傳 0...1 的目前音量。
    var levelProvider: (() -> CGFloat)?

    private struct Spring {
        var x: CGFloat
        var v: CGFloat = 0
        var target: CGFloat
        init(_ value: CGFloat) { x = value; target = value }
        mutating func step(_ dt: CGFloat, response: CGFloat, damping: CGFloat) {
            let omega = 2 * CGFloat.pi / response
            v += (-omega * omega * (x - target) - 2 * damping * omega * v) * dt
            x += v * dt
        }
        mutating func snap() { x = target; v = 0 }
        var settled: Bool { abs(x - target) < 0.002 && abs(v) < 0.01 }
    }

    private let outerHalo = CALayer()
    private let innerHalo = CALayer()
    private let bodyLayer = CALayer()
    private let sealLayer = CALayer()
    private let iconLayer = CALayer()
    private let checkLayer = CAShapeLayer()
    private var bars: [CALayer] = []

    private var width = Spring(pillSize.width)
    private var height = Spring(pillSize.height)
    private var press = Spring(1)
    private var icon = Spring(1)
    private var barsIn = Spring(0)
    private var seal = Spring(0)
    private var check = Spring(0)
    private var inner = Spring(0)
    private var outer = Spring(0)
    private var halo = Spring(0)
    private var barHeights = [CGFloat](repeating: 0, count: barCount)

    /// 最新音量在最前面；波形從中間往兩側傳出去。
    private var history = [CGFloat](repeating: 0, count: 4)
    private var lastSample: CFTimeInterval = 0
    private var smoothLevel: CGFloat = 0

    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private var modeStart: CFTimeInterval = 0
    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    override init(frame: CGRect) {
        super.init(frame: frame)
        for shape in [outerHalo, innerHalo, bodyLayer, sealLayer, iconLayer] { layer.addSublayer(shape) }
        for _ in 0..<Self.barCount {
            let bar = CALayer()
            bar.cornerRadius = 2
            bars.append(bar)
            layer.addSublayer(bar)
        }
        checkLayer.fillColor = nil
        checkLayer.strokeColor = UIColor.white.cgColor
        checkLayer.lineWidth = 5
        checkLayer.lineCap = .round
        checkLayer.lineJoin = .round
        checkLayer.strokeEnd = 0
        let path = UIBezierPath()
        path.move(to: CGPoint(x: -13, y: 1))
        path.addLine(to: CGPoint(x: -4, y: 10))
        path.addLine(to: CGPoint(x: 14, y: -10))
        checkLayer.path = path.cgPath
        layer.addSublayer(checkLayer)

        isAccessibilityElement = true
        applyColors()
        applyAccessibility()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: MicOrbView, _) in
            view.applyColors()
            view.draw(at: CACurrentMediaTime())
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 狀態

    func setMode(_ new: Mode, animated: Bool = true) {
        guard new != mode else { return }
        mode = new
        modeStart = CACurrentMediaTime()
        if new == .recording {
            history = history.map { _ in 0 }
            smoothLevel = 0
        }
        updateTargets()
        if new == .done, animated, !reduceMotion {
            // 印章從上方壓下來：先放大，彈簧拉回原尺寸
            press.x = 1.22
            check.x = 0
        }
        if !animated || reduceMotion { snapShape() }
        applyAccessibility()
        startLink()
        draw(at: CACurrentMediaTime())
    }

    private func updateTargets() {
        switch mode {
        case .idle, .disabled:
            width.target = Self.pillSize.width
            height.target = Self.pillSize.height
        case .recording:
            width.target = Self.circle
            height.target = Self.circle
        case .processing:
            width.target = 116
            height.target = 52
        case .done:
            width.target = 68
            height.target = 68
        }
        icon.target = (mode == .idle || mode == .disabled) ? 1 : 0
        barsIn.target = (mode == .recording || mode == .processing) ? 1 : 0
        seal.target = mode == .done ? 1 : 0
        check.target = mode == .done ? 1 : 0
        halo.target = mode == .recording ? 1 : 0
        inner.target = 0
        outer.target = 0
        press.target = isHighlighted ? 0.94 : 1
    }

    private func snapShape() {
        width.snap(); height.snap(); press.snap(); icon.snap()
        barsIn.snap(); seal.snap(); check.snap(); inner.snap(); outer.snap(); halo.snap()
    }

    override var isHighlighted: Bool {
        didSet {
            press.target = isHighlighted && !reduceMotion ? 0.94 : 1
            startLink()
        }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard mode != .disabled else { return false }
        let size = CGSize(width: width.target + 24, height: height.target + 24)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                      width: size.width, height: size.height).contains(point)
    }

    // MARK: - 逐格更新

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopLink() } else { startLink() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        draw(at: CACurrentMediaTime())
    }

    private func startLink() {
        guard link == nil, window != nil else { return }
        lastTick = 0
        let new = CADisplayLink(target: LinkTarget(self), selector: #selector(LinkTarget.tick(_:)))
        new.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        new.add(to: .main, forMode: .common)
        link = new
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    /// CADisplayLink 會強持有 target，用這層避免 view 無法釋放。
    private final class LinkTarget: NSObject {
        weak var owner: MicOrbView?
        init(_ owner: MicOrbView) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            guard let owner else { link.invalidate(); return }
            owner.tick(link)
        }
    }

    private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastTick == 0 ? 1.0 / 60 : min(now - lastTick, 1.0 / 20)
        lastTick = now

        if mode == .recording { sampleLevel(now) }

        // 固定小步長，掉格時彈簧也不會發散
        var left = CGFloat(dt)
        while left > 0 {
            let step = min(left, 1.0 / 240)
            left -= step
            width.step(step, response: 0.38, damping: 0.74)
            height.step(step, response: 0.38, damping: 0.74)
            press.step(step, response: 0.30, damping: 0.62)
            icon.step(step, response: 0.15, damping: 1)
            halo.step(step, response: 0.36, damping: 1)
            barsIn.step(step, response: 0.34, damping: 0.9)
            seal.step(step, response: 0.20, damping: 1)
            check.step(step, response: 0.42, damping: 1)
            // 外圈比內圈慢，講話時像墨暈開
            inner.step(step, response: 0.30, damping: 0.85)
            outer.step(step, response: 0.62, damping: 0.85)
        }
        updateBars(now, dt: CGFloat(dt))
        draw(at: now)

        let still = [width, height, press, icon, barsIn, seal, check, inner, outer, halo].allSatisfy(\.settled)
        if still, mode != .recording, mode != .processing {
            snapShape()
            draw(at: now)
            stopLink()
        }
    }

    private func sampleLevel(_ now: CFTimeInterval) {
        guard now - lastSample > 0.06 else { return }
        lastSample = now
        let raw = min(max(levelProvider?() ?? 0, 0), 1)
        smoothLevel += (raw - smoothLevel) * (raw > smoothLevel ? 0.7 : 0.3)
        history.insert(raw, at: 0)
        history.removeLast()
        guard !reduceMotion else { return }
        width.target = Self.circle + 16 * smoothLevel
        height.target = width.target
        inner.target = smoothLevel
        outer.target = smoothLevel
    }

    private func updateBars(_ now: CFTimeInterval, dt: CGFloat) {
        let envelope: [CGFloat] = [1, 0.86, 0.62, 0.40]
        for i in 0..<Self.barCount {
            let distance = abs(i - 3)
            var target: CGFloat = 0
            switch mode {
            case .recording:
                let shimmer = 0.86 + 0.14 * sin(now * 8 + Double(i) * 1.9)
                target = history[distance] * envelope[distance] * CGFloat(shimmer)
            case .processing where !reduceMotion:
                let wave = max(0, sin((now - modeStart) * 6 - Double(i) * 0.75))
                target = 0.20 * CGFloat(wave)
            default:
                break
            }
            let rate: CGFloat = target > barHeights[i] ? 26 : 13
            barHeights[i] += (target - barHeights[i]) * (1 - exp(-rate * dt))
        }
    }

    // MARK: - 繪製

    private func draw(at now: CFTimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let scale = press.x
        let w = max(width.x, 1) * scale
        let h = max(height.x, 1) * scale

        func place(_ target: CALayer, _ w: CGFloat, _ h: CGFloat) {
            target.bounds = CGRect(x: 0, y: 0, width: w, height: h)
            target.position = center
            target.cornerRadius = min(w, h) / 2
        }
        place(bodyLayer, w, h)
        place(sealLayer, w, h)
        let haloAmount = max(0, min(halo.x, 1))
        place(innerHalo, w + 14 + 14 * inner.x, h + 14 + 14 * inner.x)
        place(outerHalo, w + 20 + 40 * outer.x, h + 20 + 40 * outer.x)
        innerHalo.opacity = Float(0.14 * haloAmount)
        outerHalo.opacity = Float(0.07 * haloAmount)

        let sealAmount = Float(max(0, min(seal.x, 1)))
        sealLayer.opacity = sealAmount
        bodyLayer.opacity = mode == .disabled ? 0.35 : 1

        let iconAmount = max(0, min(icon.x, 1))
        iconLayer.position = center
        iconLayer.opacity = Float(iconAmount) * (mode == .disabled ? 0.6 : 1)
        iconLayer.setAffineTransform(CGAffineTransform(scaleX: scale * (0.6 + 0.4 * iconAmount),
                                                       y: scale * (0.6 + 0.4 * iconAmount)))

        let barAmount = max(0, min(barsIn.x, 1))
        // 減少動態效果時不做流動波形，改用淡入淡出表示還在處理
        let breathing = mode == .processing && reduceMotion ? 0.65 + 0.35 * sin((now - modeStart) * 3) : 1
        for (i, bar) in bars.enumerated() {
            // 七個點由中間往外展開
            let spread = 8.5 * (0.55 + 0.45 * barAmount)
            bar.bounds = CGRect(x: 0, y: 0, width: 4, height: 4 + 48 * barHeights[i])
            bar.position = CGPoint(x: center.x + CGFloat(i - 3) * spread * scale, y: center.y)
            bar.opacity = Float(barAmount * breathing)
        }

        checkLayer.position = center
        checkLayer.opacity = sealAmount
        checkLayer.strokeEnd = max(0, min(check.x, 1))
        // 印章微微歪一點，像真的用手蓋的
        checkLayer.setAffineTransform(CGAffineTransform(rotationAngle: -0.10).scaledBy(x: scale, y: scale))
    }

    private func applyColors() {
        let body = InkPalette.body.resolvedColor(with: traitCollection).cgColor
        let glyph = InkPalette.glyph.resolvedColor(with: traitCollection)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bodyLayer.backgroundColor = body
        innerHalo.backgroundColor = body
        outerHalo.backgroundColor = body
        sealLayer.backgroundColor = InkPalette.seal.cgColor
        for bar in bars { bar.backgroundColor = glyph.cgColor }
        let config = UIImage.SymbolConfiguration(pointSize: 28, weight: .medium)
        if let image = UIImage(systemName: "mic.fill", withConfiguration: config)?
            .withTintColor(glyph, renderingMode: .alwaysOriginal) {
            // SF Symbol 直接塞進 layer.contents 會失去顏色，先畫成點陣圖
            let rendered = UIGraphicsImageRenderer(size: image.size).image { _ in image.draw(at: .zero) }
            iconLayer.contents = rendered.cgImage
            iconLayer.contentsScale = rendered.scale
            iconLayer.bounds = CGRect(origin: .zero, size: image.size)
        }
        CATransaction.commit()
    }

    private func applyAccessibility() {
        accessibilityTraits = mode == .disabled ? [.button, .notEnabled] : [.button, .startsMediaSession]
        switch mode {
        case .recording: accessibilityLabel = "結束錄音"
        case .processing: accessibilityLabel = "整理中，點兩下可以重新錄音"
        default: accessibilityLabel = "開始說話"
        }
    }
}
