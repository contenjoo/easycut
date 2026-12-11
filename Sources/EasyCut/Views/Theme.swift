import AppKit
import SwiftUI

enum Theme {
    static func c(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
    }

    // Use the same surfaces and selection colors in AppKit and SwiftUI.
    static let timelineBG = c(19, 22, 29)
    static let rowA = c(31, 36, 46)
    static let rowB = c(27, 31, 40)
    static let captionRow = c(39, 34, 53)
    static let header = c(24, 28, 36)
    static let gridLine = c(12, 15, 21)
    static let ruler = c(17, 20, 27)
    static let rulerText = c(182, 193, 211)
    static let rulerTick = c(96, 108, 129)
    static let playhead = c(255, 100, 100)
    static let accent = c(112, 185, 255)
    static let handle = c(173, 220, 255)
    static let markRange = c(77, 160, 255, 0.17)

    static let videoClip = c(36, 94, 171)
    static let audioClip = c(20, 117, 94)
    static let imageClip = c(100, 79, 169)
    static let textClip = c(169, 85, 26)
    static let captionClip = c(105, 69, 151)
    static let captionClipSel = c(127, 86, 176)

    static let accentColor = Color(nsColor: accent)
    static let action = Color(nsColor: c(34, 102, 208))
    static let panelBG = Color(nsColor: header)
    static let surface = Color(nsColor: c(34, 40, 51))
    static let secondaryText = Color(nsColor: rulerText)
    static let inspectorInset = Color.black.opacity(0.20)
    static let inspectorCard = Color.white.opacity(0.045)
    static let inspectorBorder = Color.white.opacity(0.12)
    static let inspectorSelection = accentColor.opacity(0.14)
}
