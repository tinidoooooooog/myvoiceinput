import UIKit

/// 全 App 共用的顏色，和圖示同一套：黃底、黑色聲波。
enum Palette {
    static let yellow = color(0xFFC53A)
    static let ink = color(0x1C1A17)
    /// 蓋在黃色上的小按鈕
    static let paleYellow = color(0xFFE2A0)
    /// 一般底色上的字和圖示。黃色在白底上看不清楚，不拿來寫字
    static let text = dynamic(0x1C1A17, dark: 0xF4F4F2)
    static let key = dynamic(0xFFFFFF, dark: 0x43454A)
    /// 聆聽中黑底上的按鍵，深淺色都一樣
    static let inkKey = color(0x3A3733)
    static let inkText = color(0xF4F4F2)

    private static func color(_ hex: Int) -> UIColor {
        UIColor(red: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    private static func dynamic(_ light: Int, dark: Int) -> UIColor {
        UIColor { color($0.userInterfaceStyle == .dark ? dark : light) }
    }
}
