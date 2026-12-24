import Foundation

/// Pure HTML & SVG normalizer ensuring inline code blocks and standalone SVGs render cleanly
/// at native mobile viewport scale with UTF-8 encoding.
enum WebDocumentNormalizer: Sendable {
    /// Normalizes raw inline HTML or SVG source into a complete UTF-8 HTML5 document when needed.
    /// Full HTML documents (`<!doctype` / `<html`) are returned verbatim.
    static func normalize(source: String, kind: LocalWebPreviewTarget.InlineKind) -> String {
        switch kind {
        case .svg:
            return wrapSVG(source)
        case .html:
            let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            if lower.contains("<!doctype") || lower.contains("<html") {
                return source
            }
            if lower.hasPrefix("<svg") || (lower.hasPrefix("<?xml") && lower.contains("<svg")) {
                return wrapSVG(trimmed)
            }
            return wrapHTMLFragment(source)
        }
    }

    /// Wraps standalone `<svg>...</svg>` documents in a centered, responsive, dark/light-aware viewport.
    static func wrapSVG(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.contains("<!doctype") || lower.contains("<html") {
            return raw
        }

        return """
        <!DOCTYPE html>
        <html>
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes" />
          <style>
            :root { color-scheme: light dark; }
            html, body {
              margin: 0;
              padding: 0;
              width: 100%;
              min-height: 100dvh;
              display: flex;
              align-items: center;
              justify-content: center;
              background: #ffffff;
            }
            @media (prefers-color-scheme: dark) {
              html, body { background: #141416; }
            }
            svg {
              max-width: 100%;
              max-height: 100dvh;
              height: auto;
              display: block;
            }
            svg:not([width]) {
              width: min(100vw, 100%);
            }
          </style>
        </head>
        <body>
          \(trimmed)
        </body>
        </html>
        """
    }

    /// Wraps bare HTML fragments (missing `<!DOCTYPE>` and `<html>`) with UTF-8 and mobile viewport.
    static func wrapHTMLFragment(_ fragment: String) -> String {
        """
        <!DOCTYPE html>
        <html>
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1.0" />
          <style>
            :root { color-scheme: light dark; }
            body {
              margin: 16px;
              font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
              line-height: 1.5;
            }
          </style>
        </head>
        <body>
        \(fragment)
        </body>
        </html>
        """
    }
}
