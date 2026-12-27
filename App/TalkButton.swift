import SwiftUI

/// 讓 SwiftUI 使用與鍵盤同一顆說話鍵。
struct TalkButton: UIViewRepresentable {
    let mode: TalkView.Mode
    let level: () -> CGFloat
    let action: () -> Void

    func makeUIView(context: Context) -> TalkView {
        let view = TalkView()
        view.setMode(mode, animated: false)
        return view
    }

    func updateUIView(_ view: TalkView, context: Context) {
        view.onTap = action
        view.levelProvider = level
        view.setMode(mode)
    }
}

extension Color {
    /// 文字、連結和圖示用；黃色在白底上看不清楚，只拿來當底色
    static let ink = Color(uiColor: Palette.text)
    static let sun = Color(uiColor: Palette.yellow)
    static let card = Color(uiColor: .secondarySystemBackground)
}

/// 完成的勾勾：黃底黑勾。
struct DoneMark: View {
    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(Color(uiColor: Palette.ink), Color.sun)
    }
}

/// 黃底黑字的主要按鈕，和說話鍵同一套。
struct MainButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Color(uiColor: Palette.ink))
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Color.sun, in: RoundedRectangle(cornerRadius: 14))
            .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
    }
}
