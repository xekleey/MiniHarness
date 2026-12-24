import Foundation
import WebKit

/// Thin loader and invocation wrappers for the isolated `WKContentWorld.defaultClient`
/// browser engine (`MozillaReadability.js` + `BrowserDOMEngine.js`).
///
/// Both scripts are installed once per `WKWebViewConfiguration` as `WKUserScript`s in
/// `.defaultClient` (and lazily ensured if an inline page loaded before script injection),
/// eliminating repeated large-string IPC transfers and keeping zero `WKScriptMessageHandler` bridges.
enum BrowserUseJS {
    static let readabilitySource: String = loadBundledJS(named: "MozillaReadability")
    static let domEngineSource: String = loadBundledJS(named: "BrowserDOMEngine")

    @MainActor
    static func makeUserScripts() -> [WKUserScript] {
        var scripts: [WKUserScript] = []
        if !readabilitySource.isEmpty {
            scripts.append(
                WKUserScript(
                    source: readabilitySource,
                    injectionTime: .atDocumentEnd,
                    forMainFrameOnly: true,
                    in: .defaultClient
                )
            )
        }
        if !domEngineSource.isEmpty {
            scripts.append(
                WKUserScript(
                    source: domEngineSource,
                    injectionTime: .atDocumentEnd,
                    forMainFrameOnly: true,
                    in: .defaultClient
                )
            )
        }
        return scripts
    }

    /// Ensures the engine is present in `.defaultClient` even for `about:blank` or early calls.
    static var ensureEngineBody: String {
        """
        if (typeof globalThis.Readability !== 'function') {
            \(readabilitySource)
            if (typeof Readability === 'function') {
                globalThis.Readability = Readability;
            }
        }
        if (!globalThis.__mhBrowser) {
            \(domEngineSource)
        }
        return true;
        """
    }

    static let readBody = "return globalThis.__mhBrowser.read(maxChars);"
    static let snapshotBody = "return globalThis.__mhBrowser.snapshot(scope);"
    static let clickBody = "return globalThis.__mhBrowser.click(ref, selector, coordX, coordY);"
    static let typeBody = "return globalThis.__mhBrowser.type(ref, selector, text, clear, submit);"
    static let selectBody = "return globalThis.__mhBrowser.selectOption(ref, selector, value, label);"
    static let pressKeyBody = "return globalThis.__mhBrowser.pressKey(key, ref, selector);"
    static let hoverBody = "return globalThis.__mhBrowser.hover(ref, selector);"
    static let scrollBody = "return globalThis.__mhBrowser.scroll(direction, amount, ref, selector);"
    static let waitBody = "return await globalThis.__mhBrowser.waitFor(kind, value, timeoutSeconds);"

    static func wrappedEvalJS(_ userScript: String) -> String {
        """
        const __fn = async () => {
        \(userScript)
        };
        const __res = await __fn();
        return JSON.stringify({ ok: true, result: globalThis.__mhBrowser.serializeValue(__res, 0) });
        """
    }

    private static func loadBundledJS(named name: String) -> String {
        if let url = Bundle.main.url(forResource: name, withExtension: "js"),
           let source = try? String(contentsOf: url, encoding: .utf8) {
            return source
        }
        // Fallback for unit-test bundles hosting resources alongside the app target.
        for bundle in Bundle.allBundles {
            if let url = bundle.url(forResource: name, withExtension: "js"),
               let source = try? String(contentsOf: url, encoding: .utf8) {
                return source
            }
        }
        return ""
    }
}
