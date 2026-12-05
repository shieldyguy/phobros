import SwiftUI
import UIKit

/// Sandy, desaturated palette. "Then" is what's already there; "now" is what you're adding.
enum Theme {
    private static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
    }

    static let sand  = dyn(0xEEE7DA, 0x22201C)   // background
    static let dune  = dyn(0xE2D8C6, 0x2D2A25)   // raised surfaces, empty lanes
    static let ink   = dyn(0x3A342C, 0xE9E1D2)   // text, playhead
    static let muted = dyn(0x8C8273, 0x9C9282)   // secondary text
    static let then  = dyn(0xA79C88, 0x7E7566)   // the base
    static let now   = dyn(0x667E94, 0x9DB0C3)   // pale slate blue: what you're adding (take, "now" picture)
    static let mark  = dyn(0xD6A45A, 0xE0B46A)   // selected swap marker
    static let rec   = dyn(0xB8482E, 0xD0603F)   // paprika: the record button, and the clock while recording

    static let regular = "OpenGorton-Regular"
    static let bold = "OpenGorton-Bold"

    static func font(_ size: CGFloat, bold: Bool = false) -> Font {
        .custom(bold ? Self.bold : regular, size: size)
    }

    /// UIKit chrome (navigation bars) in the same type and colors.
    static func applyAppearance() {
        let ink = UIColor(hex: 0x3A342C)
        let nav = UINavigationBarAppearance()
        nav.configureWithTransparentBackground()
        nav.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: 0x22201C) : UIColor(hex: 0xEEE7DA) }
        let inkDyn = UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: 0xE9E1D2) : ink }
        if let f = UIFont(name: bold, size: 30) { nav.largeTitleTextAttributes = [.font: f, .foregroundColor: inkDyn] }
        if let f = UIFont(name: bold, size: 17) { nav.titleTextAttributes = [.font: f, .foregroundColor: inkDyn] }
        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = nav
        UINavigationBar.appearance().compactAppearance = nav
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension View {
    /// Root styling for every Phobros screen.
    func phobrosStyle() -> some View {
        self
            .font(Theme.font(16))
            .tint(Theme.now)
            .foregroundStyle(Theme.ink)
            .background(Theme.sand.ignoresSafeArea())
    }
}
