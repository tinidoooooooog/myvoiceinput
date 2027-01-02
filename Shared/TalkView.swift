import UIKit

/// 說話鍵：待命是黃色加一支小麥克風。按下時黑色從收音頭長滿 `inkRect`，裡面是跟著音量起伏的聲波；
/// 整理時收成一條線，寫好後黑色縮回收音頭。鍵盤和主 App 共用。
///
/// 黑色只是一個會變大變小的圖層，聲波是一個向量圖層，都不需要點陣圖，記憶體幾乎不增加。
final class TalkView: UIControl {
    /// `blocked` 是白底加斜線，`plain` 是白底、內容由外面放字，`disabled` 是還不能用。
    enum Mode { case idle, recording, processing, blocked, plain, disabled }

    private(set) var mode: Mode = .idle
    /// 回傳 0...1 的目前音量。
    var levelProvider: (() -> CGFloat)?
    /// 手指一碰到就觸發，不等放開。`blocked` 會離開目前的 App，所以等放開才算。
    var onTap: (() -> Void)?
    /// 黑色長滿後的範圍；鍵盤會連下排按鍵一起蓋住。
    var inkRect: CGRect? { didSet { if inkRect != oldValue { setNeedsLayout() } } }
    /// 麥克風下面留給文字的高度，0 是麥克風置中。
    var captionHeight: CGFloat = 0 { didSet { if captionHeight != oldValue { setNeedsLayout() } } }

    static let growTime = 0.34, shrinkTime = 0.30, waveTime = 0.42
    static let cornerRadius: CGFloat = 18
    static let captionGap: CGFloat = 18

    private let face = CALayer()
    private let mic = CAShapeLayer()
    private let slashGap = CAShapeLayer()
    private let slash = CAShapeLayer()
    private let ink = CALayer()
    private let wave = CAShapeLayer()

    private var inkToken = 0
    private(set) var isInkMoving = false
    private var micScale: CGFloat = 0.58
    private var micCenter = CGPoint.zero
    private var covers: Bool { mode == .recording || mode == .processing }
    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    override init(frame: CGRect) {
        super.init(frame: frame)
        for item in [face, mic, slashGap, slash, ink, wave] {
            // 位置全部自己控制，不要系統偷偷補動畫
            item.actions = ["position": NSNull(), "bounds": NSNull(), "path": NSNull(), "hidden": NSNull(), "opacity": NSNull(),
                            "cornerRadius": NSNull(), "transform": NSNull(), "backgroundColor": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull()]
            layer.addSublayer(item)
        }
        face.cornerRadius = Self.cornerRadius
        mic.path = Self.micPath
        let line = CGMutablePath()
        line.move(to: CGPoint(x: -50, y: -58))
        line.addLine(to: CGPoint(x: 50, y: 62))
        for (shape, width) in [(slashGap, 20.0), (slash, 8.0)] {
            shape.path = line
            shape.lineWidth = width
            shape.fillColor = nil
        }
        slash.lineCap = .round
        ink.backgroundColor = Palette.ink.cgColor
        ink.isHidden = true
        wave.fillColor = Palette.yellow.cgColor
        wave.opacity = 0
        isAccessibilityElement = true
        applyMode()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: TalkView, _) in view.applyMode() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 麥克風的收音頭、托架、底座，以中心為原點、高 132。
    private static let micPath: CGPath = {
        let path = CGMutablePath()
        path.addRoundedRect(in: CGRect(x: -21, y: -66, width: 42, height: 86), cornerWidth: 21, cornerHeight: 21)
        path.move(to: CGPoint(x: -43, y: -6))
        path.addCurve(to: CGPoint(x: 43, y: -6), control1: CGPoint(x: -43, y: 58), control2: CGPoint(x: 43, y: 58))
        path.addCurve(to: CGPoint(x: 36, y: -6), control1: CGPoint(x: 43, y: -11), control2: CGPoint(x: 36, y: -11))
        path.addCurve(to: CGPoint(x: -36, y: -6), control1: CGPoint(x: 36, y: 37), control2: CGPoint(x: -36, y: 37))
        path.addCurve(to: CGPoint(x: -43, y: -6), control1: CGPoint(x: -36, y: -11), control2: CGPoint(x: -43, y: -11))
        path.closeSubpath()
        // 和托架同一個方向畫，重疊的地方才是實心
        path.move(to: CGPoint(x: -5.5, y: 38))
        path.addLine(to: CGPoint(x: -5.5, y: 56))
        path.addLine(to: CGPoint(x: -20, y: 56))
        path.addCurve(to: CGPoint(x: -20, y: 66), control1: CGPoint(x: -27, y: 56), control2: CGPoint(x: -27, y: 66))
        path.addLine(to: CGPoint(x: 20, y: 66))
        path.addCurve(to: CGPoint(x: 20, y: 56), control1: CGPoint(x: 27, y: 66), control2: CGPoint(x: 27, y: 56))
        path.addLine(to: CGPoint(x: 5.5, y: 56))
        path.addLine(to: CGPoint(x: 5.5, y: 38))
        path.closeSubpath()
        return path
    }()

    // MARK: - 狀態

    func setMode(_ new: Mode, animated: Bool = true) {
        guard new != mode else { return }
        let wasCovering = covers
        mode = new
        applyMode()
        if covers {
            waveChanged(fresh: !wasCovering, animated: animated)
            startLink()
        } else {
            stopLink()
        }
        if covers != wasCovering {
            if animated, window != nil { layoutIfNeeded() }   // 麥克風先就定位，黑色才會縮到對的地方
            moveInk(animated: animated && window != nil)
        }
    }

    private func applyMode() {
        let light = mode == .blocked || mode == .plain
        let faceColor = (light ? Palette.key : Palette.yellow).resolvedColor(with: traitCollection).cgColor
        let glyph = (light ? Palette.text : Palette.ink).resolvedColor(with: traitCollection).cgColor
        face.backgroundColor = faceColor
        slashGap.strokeColor = faceColor
        mic.fillColor = glyph
        slash.strokeColor = glyph
        mic.isHidden = mode == .plain
        slashGap.isHidden = mode != .blocked
        slash.isHidden = mode != .blocked
        for item in [face, mic] { item.opacity = mode == .disabled ? 0.4 : 1 }
        isEnabled = mode != .disabled && mode != .plain
        describe()
    }

    /// 給 VoiceOver 唸的內容，恢復成這個狀態原本的說法。
    func describe() {
        accessibilityTraits = isEnabled ? [.button, .startsMediaSession] : [.button, .notEnabled]
        switch mode {
        case .recording: (accessibilityLabel, accessibilityValue) = ("結束說話", "聆聽中")
        case .processing: (accessibilityLabel, accessibilityValue) = ("說下一句", "整理中")
        default: (accessibilityLabel, accessibilityValue) = ("開始說話", "待命")
        }
    }

    // MARK: - 觸控

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // 聆聽中下排是按鍵，不算說話鍵
        (mode == .processing ? cover : bounds).contains(point)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        if mode != .blocked { onTap?() }
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if mode == .blocked, let touch, bounds.contains(touch.location(in: self)) { onTap?() }
    }

    override func accessibilityActivate() -> Bool {
        guard isEnabled else { return false }
        onTap?()
        return true
    }

    // MARK: - 位置

    private var cover: CGRect { inkRect ?? bounds }
    private var capsule: CGRect {
        CGRect(x: micCenter.x - 21 * micScale, y: micCenter.y - 66 * micScale, width: 42 * micScale, height: 86 * micScale)
    }

    /// 麥克風下面文字的起點
    var captionTop: CGFloat { micCenter.y + 66 * micScale + Self.captionGap }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0 else { return }
        face.frame = bounds
        micScale = bounds.height < 150 ? 0.48 : 0.58
        micCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        if captionHeight > 0 {
            let room = bounds.height - 20 - Self.captionGap - captionHeight
            micScale = max(0.26, min(micScale, room / 132))
            let block = 132 * micScale + Self.captionGap + captionHeight
            micCenter.y = (bounds.height - block) / 2 + 66 * micScale
        }
        for shape in [mic, slashGap, slash] {
            shape.position = micCenter
            shape.setAffineTransform(CGAffineTransform(scaleX: micScale, y: micScale))
        }
        wave.frame = cover
        if !isInkMoving {
            place(covers ? cover : capsule, radius: covers ? Self.cornerRadius : 21 * micScale)
        }
        if covers { drawWave() }
    }

    private func place(_ rect: CGRect, radius: CGFloat) {
        ink.position = CGPoint(x: rect.midX, y: rect.midY)
        ink.bounds = CGRect(origin: .zero, size: rect.size)
        ink.cornerRadius = radius
    }

    // MARK: - 黑色長滿與縮回

    /// 從目前畫面上的大小接著動，中途再點也不會跳。
    private func moveInk(animated: Bool) {
        let covering = covers
        inkToken += 1
        let token = inkToken
        let shown = isInkMoving ? ink.presentation() : nil
        let start = shown.map { ($0.position, $0.bounds, $0.cornerRadius) }
            ?? (covering ? (CGPoint(x: capsule.midX, y: capsule.midY), CGRect(origin: .zero, size: capsule.size), 21 * micScale)
                         : (ink.position, ink.bounds, ink.cornerRadius))
        let waveOpacity = isInkMoving ? wave.presentation()?.opacity ?? wave.opacity : wave.opacity
        ink.removeAllAnimations()
        wave.removeAllAnimations()
        ink.isHidden = false
        ink.opacity = 1
        wave.opacity = covering ? 1 : 0

        guard animated else { return inkArrived(token) }
        isInkMoving = true
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in self?.inkArrived(token) }
        if reduceMotion {
            place(cover, radius: Self.cornerRadius)
            ink.opacity = covering ? 1 : 0
            animate(ink, "opacity", from: covering ? 0 : 1, to: covering ? 1 : 0, 0.16, .init(name: .easeOut))
            animate(wave, "opacity", from: waveOpacity, to: covering ? 1 : 0, 0.16, .init(name: .easeOut))
        } else {
            let rect = covering ? cover : capsule
            place(rect, radius: covering ? Self.cornerRadius : 21 * micScale)
            let time = covering ? Self.growTime : Self.shrinkTime
            let curve = covering ? CAMediaTimingFunction(controlPoints: 0.2, 0.85, 0.2, 1) : CAMediaTimingFunction(controlPoints: 0.45, 0, 0.15, 1)
            animate(ink, "position", from: NSValue(cgPoint: start.0), to: NSValue(cgPoint: ink.position), time, curve)
            animate(ink, "bounds", from: NSValue(cgRect: start.1), to: NSValue(cgRect: ink.bounds), time, curve)
            animate(ink, "cornerRadius", from: start.2, to: ink.cornerRadius, time, curve)
            animate(wave, "opacity", from: waveOpacity, to: covering ? 1 : 0, covering ? 0.1 : 0.08, .init(name: .easeOut), delay: covering ? 0.08 : 0)
        }
        CATransaction.commit()
    }

    private func animate(_ target: CALayer, _ key: String, from: Any, to: Any, _ duration: TimeInterval,
                         _ curve: CAMediaTimingFunction, delay: TimeInterval = 0) {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = curve
        if delay > 0 {
            animation.beginTime = target.convertTime(CACurrentMediaTime(), from: nil) + delay
            animation.fillMode = .backwards
        }
        target.add(animation, forKey: key)
    }

    private func inkArrived(_ token: Int) {
        guard token == inkToken else { return }   // 中途又點了，由新的那次收尾
        isInkMoving = false
        place(covers ? cover : capsule, radius: covers ? Self.cornerRadius : 21 * micScale)
        ink.isHidden = !covers
    }

    // MARK: - 聲波

    private struct Lobe { var level: CGFloat = 0; var shown: CGFloat = 0 }
    private struct Bump { let center, spread, up, down: CGFloat }

    /// 聲波的大小都在這裡調，單位是點。
    private enum WaveSize {
        static let width: CGFloat = 128        // 說話中
        static let busyWidth: CGFloat = 102    // 整理中
        static let startWidth: CGFloat = 24    // 開始時從中間這麼寬長出去
        static let line: CGFloat = 5.2         // 沒聲音時的細線粗細
        static let peak: CGFloat = 30          // 波峰高度的基準，上下各乘 0.72 到 1.22，合起來最高約 65
        static let peakSpread: CGFloat = 0.075 // 波峰胖瘦，佔寬度的比例
        static let ripple: CGFloat = 7         // 整理中來回走的小鼓起，上下各多這麼高
        static let rippleSpread: CGFloat = 0.1
        static let peaks = 5
    }

    private static let lobeCount = WaveSize.peaks
    private static let lobesPerSecond = 5.2
    /// 最後一個是正在說的，前面的往左流走
    private var lobes = [Lobe](repeating: Lobe(), count: lobeCount + 1)
    private var newest = 0
    private var progress = 0.0                 // 正在說的這一格走了多少，0...1
    private var ripple: CGFloat = 0            // 整理中那個小鼓起的大小
    private var modeStart: CFTimeInterval = 0
    private var reachFrom = WaveSize.startWidth / 2        // 聲波半寬的動畫
    private var middleFrom: CGFloat = 0, middleShown: CGFloat = 0   // 聲波中線高度的動畫，和寬度一起變
    private var reachStart: CFTimeInterval = 0
    private var reachTime = TalkView.waveTime

    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0

    private func eased(at now: CFTimeInterval) -> CGFloat {
        let t = reachTime > 0 ? min(max((now - reachStart) / reachTime, 0), 1) : 1
        return CGFloat(1 - pow(1 - t, 3))
    }

    private func reach(at now: CFTimeInterval) -> CGFloat {
        let target = (mode == .processing ? WaveSize.busyWidth : WaveSize.width) / 2
        return reachFrom + (target - reachFrom) * eased(at: now)
    }

    /// 聆聽中在按鍵上方的空間置中，整理中在整塊黑色置中。
    private var middle: CGFloat { mode == .processing ? cover.height / 2 : bounds.midY - cover.minY }
    private func middle(at now: CFTimeInterval) -> CGFloat { middleFrom + (middle - middleFrom) * eased(at: now) }

    private func waveChanged(fresh: Bool, animated: Bool) {
        let now = CACurrentMediaTime()
        middleFrom = fresh ? middle : middleShown
        // 從畫面上目前的寬度接著變
        reachFrom = fresh ? WaveSize.startWidth / 2 : wave.path.map { $0.boundingBoxOfPath.width / 2 } ?? WaveSize.startWidth / 2
        reachStart = now + (fresh ? 0.09 : 0)
        reachTime = !animated || reduceMotion ? 0 : mode == .processing ? 0.26 : Self.waveTime
        modeStart = now
        if mode == .recording {
            lobes = lobes.map { _ in Lobe() }
            newest = 0
            progress = 0
        }
        if fresh { ripple = 0 }
        drawWave()
    }

    private func startLink() {
        guard link == nil, window != nil else { return }
        lastTick = 0
        let new = CADisplayLink(target: LinkTarget(self), selector: #selector(LinkTarget.tick(_:)))
        new.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        new.add(to: .main, forMode: .common)
        link = new
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopLink() } else if covers { startLink() }
    }

    /// CADisplayLink 會強持有 target，用這層避免 view 無法釋放。
    private final class LinkTarget: NSObject {
        weak var owner: TalkView?
        init(_ owner: TalkView) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            guard let owner else { return link.invalidate() }
            owner.tick(link.timestamp)
        }
    }

    private func tick(_ now: CFTimeInterval) {
        let dt = lastTick == 0 ? 1.0 / 60 : min(now - lastTick, 0.1)
        lastTick = now
        if mode == .recording {
            let level = min(max(levelProvider?() ?? 0, 0), 1)
            if reduceMotion {
                for i in lobes.indices { lobes[i].level = level }
            } else {
                progress += dt * Self.lobesPerSecond
                if progress >= 1 {
                    progress -= 1
                    newest += 1
                    lobes.removeFirst()
                    lobes.append(Lobe())
                }
                lobes[lobes.count - 1].level = max(lobes[lobes.count - 1].level, level)
            }
        } else {
            for i in lobes.indices { lobes[i].level = 0 }
        }
        let ease = CGFloat(1 - exp(-18 * dt))
        for i in lobes.indices { lobes[i].shown += (lobes[i].level - lobes[i].shown) * ease }
        let wanted: CGFloat = mode == .processing && !reduceMotion && now - modeStart > 0.2 ? 1 : 0
        ripple += (wanted - ripple) * CGFloat(1 - exp(-12 * dt))
        // 減少動態時不來回走，改成慢慢變淡變亮
        if reduceMotion, !isInkMoving {
            wave.opacity = mode == .processing ? Float(0.72 + 0.28 * cos((now - modeStart) * 3)) : 1
        }
        drawWave()
    }

    /// 同一格每次都要一樣高低，才不會抖。
    private static func noise(_ i: Int) -> CGFloat {
        let x = sin(Double(i) * 127.1) * 43758.5453
        return CGFloat(x - x.rounded(.down))
    }

    private func drawWave() {
        let size = cover.size
        guard size.width > 40 else { return }
        let now = CACurrentMediaTime()
        var bumps: [Bump] = []
        for (slot, lobe) in lobes.enumerated() where lobe.shown > 0.004 {
            let age = CGFloat(Self.lobeCount - slot), index = newest - Self.lobeCount + slot
            let center = reduceMotion ? (CGFloat(slot) + 0.5) / CGFloat(lobes.count)
                : 1 - (age + CGFloat(progress) + 0.4) / CGFloat(Self.lobeCount)
            let height = lobe.shown * WaveSize.peak
            bumps.append(Bump(center: center, spread: WaveSize.peakSpread,
                              up: height * (0.72 + 0.5 * Self.noise(index)), down: height * (0.72 + 0.5 * Self.noise(index + 50))))
        }
        if ripple > 0.01 {
            let t = max(0, now - modeStart - 0.2)
            bumps.append(Bump(center: 0.5 + 0.36 * CGFloat(sin(t / 0.24)), spread: WaveSize.rippleSpread,
                              up: WaveSize.ripple * ripple, down: WaveSize.ripple * ripple))
        }
        middleShown = middle(at: now)
        wave.path = Self.wavePath(center: CGPoint(x: size.width / 2, y: middleShown), reach: reach(at: now), bumps: bumps)
    }

    /// 和圖示同一種畫法：幾個鼓起的波峰連成一整塊，兩端收尖。
    private static func wavePath(center: CGPoint, reach: CGFloat, bumps: [Bump]) -> CGPath {
        let count = 150
        var top: [CGPoint] = [], bottom: [CGPoint] = []
        top.reserveCapacity(count * 2 + 2)
        bottom.reserveCapacity(count + 1)
        for i in 0...count {
            let t = CGFloat(i) / CGFloat(count)
            let edge = pow(sin(min(1, min(t, 1 - t) / 0.085) * .pi / 2), 0.9)
            var up = WaveSize.line / 2, down = WaveSize.line / 2
            for bump in bumps {
                let d = (t - bump.center) / bump.spread
                guard abs(d) < 3.5 else { continue }
                let g = exp(-d * d)
                up += bump.up * g
                down += bump.down * g
            }
            let x = center.x - reach + 2 * reach * t
            top.append(CGPoint(x: x, y: center.y - up * edge))
            bottom.append(CGPoint(x: x, y: center.y + down * edge))
        }
        let path = CGMutablePath()
        path.addLines(between: top + bottom.reversed())
        path.closeSubpath()
        return path
    }
}
