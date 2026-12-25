import AppKit
import CoreText

/// Pixel-independent layout based on the visible bounds of the actual numerals.
public struct BadgeTypography {
    public static let height: CGFloat = 20
    public static let strokeWidth: CGFloat = 1.5
    public let font: NSFont
    public let line: CTLine
    public let digitBounds: CGRect
    public let baselineY: CGFloat
    public let gaugeCenter: CGPoint
    public let gaugeRadius: CGFloat
    public let textWidth: CGFloat
    public var itemWidth: CGFloat {
        QuotaPresentation.compactItemWidth(textWidth: textWidth)
    }

    public init(text: String) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        self.font = font
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        func makeLine(_ value: String) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: attributes))
        }
        let line = makeLine(text)
        self.line = line
        let digits = text.filter(\.isNumber)
        let digitLine = makeLine(digits.isEmpty ? "0" : digits)
        let bounds = CTLineGetBoundsWithOptions(digitLine, [.useGlyphPathBounds])
        digitBounds = bounds
        baselineY = (Self.height - bounds.height) / 2 - bounds.minY
        let outerDiameter = min(QuotaPresentation.gaugeWidth, bounds.height)
        gaugeRadius = (outerDiameter - Self.strokeWidth) / 2
        // Align the outside of the stroke with the actual top of the digits.
        gaugeCenter = CGPoint(x: QuotaPresentation.gaugeWidth / 2, y: baselineY + bounds.maxY - outerDiameter / 2)
        textWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }
}
