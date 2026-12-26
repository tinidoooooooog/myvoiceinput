import SwiftUI

/// 讓 SwiftUI 使用與鍵盤同一顆麥克風鍵。
struct MicOrb: UIViewRepresentable {
    let mode: MicOrbView.Mode
    let level: () -> CGFloat
    let action: () -> Void

    func makeUIView(context: Context) -> MicOrbView {
        let view = MicOrbView()
        view.setMode(mode, animated: false)
        view.addAction(UIAction { _ in context.coordinator.action() }, for: .touchUpInside)
        return view
    }

    func updateUIView(_ view: MicOrbView, context: Context) {
        context.coordinator.action = action
        view.levelProvider = level
        view.setMode(mode)
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    final class Coordinator {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
    }
}

extension Color {
    static let ink = Color(uiColor: InkPalette.body)
    static let inkGlyph = Color(uiColor: InkPalette.glyph)
    static let seal = Color(uiColor: InkPalette.seal)
    static let card = Color(uiColor: .secondarySystemBackground)
}

/// 黑底膠囊按鈕，和麥克風鍵同一種墨色。
struct InkButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Color.inkGlyph)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Color.ink, in: Capsule())
            .opacity(isEnabled ? 1 : 0.35)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.65), value: configuration.isPressed)
    }
}
