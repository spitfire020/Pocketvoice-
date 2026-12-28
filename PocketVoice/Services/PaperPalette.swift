import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Single Paper Reader palette shared by the app, Widgets, and Share Extension.
/// RGB values are 0...255 so every target can resolve the same hex without
/// drifting copies.
enum PaperPalette {
    struct RGB: Equatable, Sendable {
        let r: Double
        let g: Double
        let b: Double

        var color: Color {
            Color(red: r / 255, green: g / 255, blue: b / 255)
        }

        #if canImport(UIKit)
        var uiColor: UIColor {
            UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
        }
        #endif
    }

    /// Light canvas `#FAF6EF`
    static let canvasLight = RGB(r: 250, g: 246, b: 239)
    /// Dark canvas `#171512`
    static let canvasDark = RGB(r: 23, g: 21, b: 18)
    /// Light card `#FFFFFF`
    static let cardLight = RGB(r: 255, g: 255, b: 255)
    /// Dark card `#221F1B`
    static let cardDark = RGB(r: 34, g: 31, b: 27)
    /// Light elevated `(243, 237, 226)`
    static let elevatedLight = RGB(r: 243, g: 237, b: 226)
    /// Dark elevated `(42, 38, 33)`
    static let elevatedDark = RGB(r: 42, g: 38, b: 33)
    /// Light ink `#1C1917`
    static let inkLight = RGB(r: 28, g: 25, b: 23)
    /// Dark ink `#F5EFE6`
    static let inkDark = RGB(r: 245, g: 239, b: 230)
    /// Light muted `#6B645E`
    static let mutedLight = RGB(r: 107, g: 100, b: 94)
    /// Dark muted `#A8A29E`
    static let mutedDark = RGB(r: 168, g: 162, b: 158)
    /// Light amber `#D97706`
    static let amberLight = RGB(r: 217, g: 119, b: 6)
    /// Dark amber `#F59E0B`
    static let amberDark = RGB(r: 245, g: 158, b: 11)
    /// Light accent text `#9A3412`
    static let accentTextLight = RGB(r: 154, g: 52, b: 18)
    /// Light highlight `#FDE68A`
    static let highlightLight = RGB(r: 253, g: 230, b: 138)
    /// Dark highlight `(120, 76, 20)`
    static let highlightDark = RGB(r: 120, g: 76, b: 20)
    /// Light success `#156534`
    static let successLight = RGB(r: 21, g: 101, b: 52)
    /// Dark success `#4ADE80`
    static let successDark = RGB(r: 74, g: 222, b: 128)
    /// Light danger `#B91C1C`
    static let dangerLight = RGB(r: 185, g: 28, b: 28)
    /// Dark danger `#F87171`
    static let dangerDark = RGB(r: 248, g: 113, b: 113)
    /// Light record `(185, 65, 18)`
    static let recordLight = RGB(r: 185, g: 65, b: 18)
    /// Dark record `(224, 108, 48)`
    static let recordDark = RGB(r: 224, g: 108, b: 48)

    static func canvas(dark: Bool) -> RGB { dark ? canvasDark : canvasLight }
    static func card(dark: Bool) -> RGB { dark ? cardDark : cardLight }
    static func elevated(dark: Bool) -> RGB { dark ? elevatedDark : elevatedLight }
    static func ink(dark: Bool) -> RGB { dark ? inkDark : inkLight }
    static func muted(dark: Bool) -> RGB { dark ? mutedDark : mutedLight }
    static func amber(dark: Bool) -> RGB { dark ? amberDark : amberLight }

    /// Sepia reader background
    static let sepiaBackground = RGB(r: 245, g: 232, b: 209)
    /// Sepia reader ink
    static let sepiaInk = RGB(r: 64, g: 46, b: 31)

    static let continueDeepLink = URL(string: "pocketvoice://continue")!
}
