import SwiftUI
import SwiftUIMath
import UIKit

/// Offscreen Retina rasterizer and bounded `NSCache` for `SwiftUIMath` LaTeX formulas.
///
/// Renders each unique formula once via SwiftUI `ImageRenderer` into an `.alwaysTemplate`
/// `UIImage` (zero `UIHostingConfiguration` inside cells). Because template images inherit
/// `UIImageView.tintColor` and `NSAttributedString` `.foregroundColor`, Light/Dark theme
/// switches work automatically without re-rendering a single formula.
@MainActor
final class MathFormulaRasterizer {
    static let shared = MathFormulaRasterizer()

    enum DisplayStyle: String, Sendable {
        case display
        case inline
    }

    final class RenderedFormula: NSObject {
        let image: UIImage
        let size: CGSize
        let baselineOffset: CGFloat

        init(image: UIImage, size: CGSize, baselineOffset: CGFloat) {
            self.image = image
            self.size = size
            self.baselineOffset = baselineOffset
        }
    }

    private let cache: NSCache<NSString, RenderedFormula> = {
        let cache = NSCache<NSString, RenderedFormula>()
        cache.countLimit = 400
        return cache
    }()

    private init() {}

    /// Synchronously retrieves or offscreen-renders a template Retina `UIImage` + exact size for `latex`.
    func render(
        latex: String,
        style: DisplayStyle,
        fontSize: CGFloat,
        displayScale: CGFloat? = nil
    ) -> RenderedFormula? {
        let cleaned = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        let resolvedScale = Self.resolveDisplayScale(displayScale)
        let scaleBucket = Int((resolvedScale * 10).rounded())
        let key = "\(style.rawValue)|\(Int((fontSize * 10).rounded()))|\(scaleBucket)|\(cleaned)" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }

        let typesettingStyle: Math.TypesettingStyle = (style == .display) ? .display : .text
        let mathView = Math(cleaned)
            .mathTypesettingStyle(typesettingStyle)
            .mathFont(Math.Font(name: .latinModern, size: fontSize))
            .foregroundStyle(Color.black)
            .fixedSize()

        let renderer = ImageRenderer(content: mathView)
        renderer.scale = resolvedScale

        guard let cgImage = renderer.cgImage else { return nil }
        let pointSize = CGSize(
            width: CGFloat(cgImage.width) / renderer.scale,
            height: CGFloat(cgImage.height) / renderer.scale
        )
        guard pointSize.width > 0.5, pointSize.height > 0.5 else { return nil }

        let templateImage = UIImage(cgImage: cgImage, scale: renderer.scale, orientation: .up)
            .withRenderingMode(.alwaysTemplate)

        // Vertically center inline math cleanly against body x-height.
        let baselineOffset: CGFloat
        if style == .inline {
            let bodyFont = UIFont.systemFont(ofSize: fontSize)
            baselineOffset = ((bodyFont.capHeight - pointSize.height) / 2.0).rounded(.toNearestOrAwayFromZero)
        } else {
            baselineOffset = 0
        }

        let entry = RenderedFormula(image: templateImage, size: pointSize, baselineOffset: baselineOffset)
        cache.setObject(entry, forKey: key)
        return entry
    }

    /// Creates an inline `NSTextAttachment` carrying the cached template formula image & exact bounds.
    func inlineAttachment(
        for latex: String,
        fontSize: CGFloat,
        displayScale: CGFloat? = nil
    ) -> NSTextAttachment? {
        guard let rendered = render(latex: latex, style: .inline, fontSize: fontSize, displayScale: displayScale) else {
            return nil
        }
        let attachment = NSTextAttachment()
        attachment.image = rendered.image
        attachment.bounds = CGRect(
            x: 0,
            y: rendered.baselineOffset,
            width: rendered.size.width,
            height: rendered.size.height
        )
        return attachment
    }

    func removeAll() {
        cache.removeAllObjects()
    }

    private static func resolveDisplayScale(_ explicitScale: CGFloat?) -> CGFloat {
        if let explicitScale, explicitScale > 0 {
            return max(2.0, explicitScale)
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let activeScale = scenes.first(where: { $0.activationState == .foregroundActive })?.screen.scale,
           activeScale > 0 {
            return max(2.0, activeScale)
        }
        if let anySceneScale = scenes.first?.screen.scale, anySceneScale > 0 {
            return max(2.0, anySceneScale)
        }
        let traitScale = UITraitCollection.current.displayScale
        return max(2.0, traitScale > 0 ? traitScale : 3.0)
    }
}
