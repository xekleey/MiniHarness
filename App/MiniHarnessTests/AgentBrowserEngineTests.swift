import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import Testing
import WebKit
@testable import MiniHarness

@Suite("Agent Browser Engine & Web Tools Integration Tests")
struct AgentBrowserEngineTests {
    @Test("WebViewPlacementPlan transitions cleanly across anchor, PiP preview, fullscreen interactive, and session deletion")
    func placementPlanTransitions() {
        var plan = WebViewPlacementPlan()

        plan.registerTab("web-1", sessionID: "sess-a")
        #expect(plan.target(for: "web-1") == .globalAnchor)
        #expect(plan.isHeadless("web-1"))
        #expect(!plan.isInteractive("web-1"))

        // Floating PiP preview claims web-1 in window -> visible but still headless (keyboard/touch suppressed)
        plan.claim("web-1", slotID: 10, mode: .preview, inWindow: true)
        #expect(plan.target(for: "web-1") == .slot(10, mode: .preview))
        #expect(plan.isHeadless("web-1"))
        #expect(!plan.isInteractive("web-1"))

        // Fullscreen interactive claims web-1 -> strictly supersedes PiP preview
        plan.claim("web-1", slotID: 20, mode: .interactive, inWindow: true)
        #expect(plan.target(for: "web-1") == .slot(20, mode: .interactive))
        #expect(!plan.isHeadless("web-1"))
        #expect(plan.isInteractive("web-1"))

        // Even if PiP re-claims with a newer sequence while fullscreen is open, interactive still wins
        plan.claim("web-1", slotID: 11, mode: .preview, inWindow: true)
        #expect(plan.target(for: "web-1") == .slot(20, mode: .interactive))

        // Fullscreen leaves window -> falls back immediately to latest in-window PiP preview
        plan.setSlotInWindow("web-1", slotID: 20, inWindow: false)
        #expect(plan.target(for: "web-1") == .slot(11, mode: .preview))
        #expect(plan.isHeadless("web-1"))

        // PiP releases -> returns immediately to globalAnchor
        plan.release("web-1", slotID: 10)
        plan.release("web-1", slotID: 11)
        plan.release("web-1", slotID: 20)
        #expect(plan.target(for: "web-1") == .globalAnchor)
        #expect(plan.isHeadless("web-1"))

        // Session deleted -> detached to .none and deletedSessions stays bounded
        plan.sessionDeleted("sess-a")
        #expect(plan.target(for: "web-1") == .none)
        #expect(!plan.deletedSessions.contains("sess-a"))
    }

    @Test("WebViewPreviewLayout computes width-fit top-aligned transform without altering logical bounds")
    func previewTransformLayoutMath() {
        let desktop = WebViewPreviewLayout.compute(
            logicalSize: CGSize(width: 1280, height: 800),
            hostSize: CGSize(width: 176, height: 112)
        )
        #expect(abs(desktop.scale - (176.0 / 1280.0)) < 0.0001)
        #expect(desktop.bounds == CGRect(x: 0, y: 0, width: 1280, height: 800))
        #expect(abs(desktop.center.x - 88.0) < 0.0001)
        #expect(abs(desktop.center.y - 55.0) < 0.0001)

        let mobile = WebViewPreviewLayout.compute(
            logicalSize: CGSize(width: 390, height: 844),
            hostSize: CGSize(width: 124, height: 180)
        )
        #expect(abs(mobile.scale - (124.0 / 390.0)) < 0.0001)
        #expect(mobile.bounds == CGRect(x: 0, y: 0, width: 390, height: 844))
        #expect(abs(mobile.center.x - 62.0) < 0.0001)
    }

    @Test("BrowserPiPSnapPlanner snaps to nearest corner and clamps within safe insets")
    func pipCornerSnappingAndClamping() {
        let container = CGSize(width: 393, height: 680)
        let card = CGSize(width: 176, height: 138)

        #expect(
            BrowserPiPSnapPlanner.nearestCorner(
                to: CGPoint(x: 340, y: 80),
                cardSize: card,
                containerSize: container
            ) == .topTrailing
        )
        #expect(
            BrowserPiPSnapPlanner.nearestCorner(
                to: CGPoint(x: 40, y: 600),
                cardSize: card,
                containerSize: container
            ) == .bottomLeading
        )

        let clamped = BrowserPiPSnapPlanner.clampedPoint(
            CGPoint(x: -100, y: 999),
            cardSize: card,
            containerSize: container
        )
        #expect(clamped.x >= 12 + card.width / 2 - 0.01)
        #expect(clamped.y <= container.height - 12 - card.height / 2 + 0.01)
    }

    @Test("AsyncSerialGate invalidation immediately fails queued waiters on tab teardown")
    @MainActor
    func asyncSerialGateInvalidationUnblocksWaiters() async throws {
        let gate = AsyncSerialGate()
        let holder = Task { @MainActor in
            try await gate.withLock {
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        try? await Task.sleep(for: .milliseconds(20))

        let waiter = Task { @MainActor in
            try await gate.withLock {
                return "should_not_run"
            }
        }
        try? await Task.sleep(for: .milliseconds(20))

        gate.invalidate(with: ModelRecoverableError(code: "tab_closed", message: "Closed"))

        do {
            _ = try await waiter.value
            Issue.record("Expected invalidated waiter to throw")
        } catch let error as ModelRecoverableError {
            #expect(error.code == "tab_closed")
        }
        _ = try? await holder.value
    }

    @Test("HeadlessUIRule suppresses credential prompts headless, preserves TLS, and throttles logs")
    func headlessUIRulesAndThrottle() {
        #expect(HeadlessUIRule.authDisposition(method: NSURLAuthenticationMethodHTTPBasic, headless: true) == .cancelAuthenticationChallenge)
        #expect(HeadlessUIRule.authDisposition(method: NSURLAuthenticationMethodHTTPDigest, headless: true) == .cancelAuthenticationChallenge)
        #expect(HeadlessUIRule.authDisposition(method: NSURLAuthenticationMethodNTLM, headless: true) == .cancelAuthenticationChallenge)
        #expect(HeadlessUIRule.authDisposition(method: NSURLAuthenticationMethodServerTrust, headless: true) == .performDefaultHandling)
        #expect(HeadlessUIRule.authDisposition(method: NSURLAuthenticationMethodHTTPBasic, headless: false) == .performDefaultHandling)

        #expect(!HeadlessUIRule.touchUIEnabled(headless: true))
        #expect(HeadlessUIRule.touchUIEnabled(headless: false))

        var throttle = HeadlessUILogThrottle()
        #expect(throttle.admit("keyboard|example.com", now: 100) == 0)
        #expect(throttle.admit("keyboard|example.com", now: 102) == nil)
        #expect(throttle.admit("keyboard|example.com", now: 105) == nil)
        #expect(throttle.admit("keyboard|example.com", now: 111) == 2)
    }

    @Test("BrowserGlobalEvictionPlanner evicts oldest idle sibling first, then oldest busy sibling")
    func globalEvictionPlannerPriorities() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let t1 = Date(timeIntervalSince1970: 1010)
        let t2 = Date(timeIntervalSince1970: 1020)

        let belowCap = BrowserGlobalEvictionPlanner.planSlotRequest(
            requesterPoolKey: "req",
            allTabs: [
                BrowserPoolTabMeta(poolKey: "sib-1", tabID: 1, inUse: false, lastActivityDate: t0),
            ],
            globalCap: 6
        )
        #expect(belowCap == .slotAvailable)

        let evictIdle = BrowserGlobalEvictionPlanner.planSlotRequest(
            requesterPoolKey: "req",
            allTabs: [
                BrowserPoolTabMeta(poolKey: "sib-busy", tabID: 1, inUse: true, lastActivityDate: t0),
                BrowserPoolTabMeta(poolKey: "sib-idle-old", tabID: 2, inUse: false, lastActivityDate: t1),
                BrowserPoolTabMeta(poolKey: "sib-idle-new", tabID: 3, inUse: false, lastActivityDate: t2),
            ],
            globalCap: 3
        )
        #expect(evictIdle == .evictIdle(poolKey: "sib-idle-old", tabID: 2))

        let preemptBusy = BrowserGlobalEvictionPlanner.planSlotRequest(
            requesterPoolKey: "req",
            allTabs: [
                BrowserPoolTabMeta(poolKey: "sib-1", tabID: 1, inUse: true, lastActivityDate: t2),
                BrowserPoolTabMeta(poolKey: "sib-2", tabID: 2, inUse: true, lastActivityDate: t0),
            ],
            globalCap: 2
        )
        #expect(preemptBusy == .preemptBusy(poolKey: "sib-2", tabID: 2))

        let denied = BrowserGlobalEvictionPlanner.planSlotRequest(
            requesterPoolKey: "req",
            allTabs: [
                BrowserPoolTabMeta(poolKey: "req", tabID: 1, inUse: false, lastActivityDate: t0),
                BrowserPoolTabMeta(poolKey: "req", tabID: 2, inUse: false, lastActivityDate: t1),
            ],
            globalCap: 2
        )
        #expect(denied == .denied)
    }

    @Test("AsyncSerialGate strictly serializes concurrent operations in FIFO order")
    @MainActor
    func asyncSerialGateFIFOOrdering() async throws {
        @MainActor
        final class Log {
            var events: [String] = []
        }
        let gate = AsyncSerialGate()
        let log = Log()

        let t1 = Task { @MainActor in
            try await gate.withLock {
                log.events.append("start-1")
                try? await Task.sleep(for: .milliseconds(40))
                log.events.append("end-1")
            }
        }
        let t2 = Task { @MainActor in
            try await gate.withLock {
                log.events.append("start-2")
                try? await Task.sleep(for: .milliseconds(10))
                log.events.append("end-2")
            }
        }
        let t3 = Task { @MainActor in
            try await gate.withLock {
                log.events.append("start-3")
                log.events.append("end-3")
            }
        }

        try await t1.value
        try await t2.value
        try await t3.value
        #expect(log.events == ["start-1", "end-1", "start-2", "end-2", "start-3", "end-3"])
    }

    @Test("BrowserDOMEngine prioritizes active modal dialogs and filters occluded background buttons")
    @MainActor
    func realWKWebViewModalFocusAndOcclusion() async throws {
        let tab = AgentBrowserTab(
            id: 2,
            sessionID: SessionID(),
            userAgentProfile: .desktopSafari,
            customUserAgent: "",
            allowLoopback: true,
            websiteDataStore: .nonPersistent()
        )
        defer { tab.tearDown() }

        let html = """
        <!DOCTYPE html>
        <html>
          <head><title>Modal Test</title></head>
          <body>
            <button id="bgBtn">Background Action</button>
            <dialog open style="position:fixed; inset:100px; z-index:999; width:400px; height:220px;">
              <h2>Confirm Login</h2>
              <button id="modalBtn">Accept Cookies</button>
            </dialog>
          </body>
        </html>
        """
        try await tab.loadHTML(html, baseURL: URL(string: "https://example.test/modal"))

        let snapRaw = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(BrowserUseJS.snapshotBody, arguments: ["scope": "viewport"])
        } as? String
        let snapStr = try #require(snapRaw)
        let snapJSON = try #require(JSONSerialization.jsonObject(with: Data(snapStr.utf8)) as? [String: Any])
        let snapText = try #require(snapJSON["snapshot"] as? String)
        #expect(snapJSON["hasModal"] as? Bool == true)
        #expect(snapText.contains("[Active Modal]"))
        #expect(snapText.contains("Accept Cookies"))
        #expect(!snapText.contains("Background Action"))
    }

    @Test("BrowserDOMEngine handles deep 14-level DOM, Shadow DOM, zero DOM mutation, Mozilla Readability, select, press_key, wait, and dialog capture")
    @MainActor
    func realWKWebViewDeepDOMShadowReadabilityAndPrimitives() async throws {
        let sessionID = SessionID()
        let tab = AgentBrowserTab(
            id: 1,
            sessionID: sessionID,
            userAgentProfile: .desktopSafari,
            customUserAgent: "",
            allowLoopback: true,
            websiteDataStore: .nonPersistent()
        )
        defer { tab.tearDown() }

        let html = """
        <!DOCTYPE html>
        <html>
          <head><title>Deep SPA & Readability Demo</title></head>
          <body>
            <nav><a href="/nav">Top Nav</a></nav>
            <article>
              <h1>Production Engineering Guide</h1>
              <p>Modern applications wrap controls inside many layout containers, and a robust agent browser must never truncate at arbitrary DOM depth.</p>
              <p>This article verifies <strong>Mozilla Readability</strong> extraction alongside clean Markdown formatting and fenced code blocks.</p>
              <pre><code class="language-swift">let answer = 42</code></pre>
            </article>
            <div><div><div><div><div><div><div><div><div><div><div><div><div><div>
              <label for="planSel">Plan Tier</label>
              <select id="planSel">
                <option value="free">Free</option>
                <option value="pro">Pro Plan</option>
              </select>
              <input id="nameInput" type="text" placeholder="Your name" />
              <button id="deepBtn" onclick="document.getElementById('out').innerText = 'Hello ' + document.getElementById('nameInput').value + ' (' + document.getElementById('planSel').value + ')'; setTimeout(() => { const d = document.createElement('div'); d.id = 'asyncBadge'; d.innerText = 'ASYNC_READY'; document.body.appendChild(d); }, 80);">Deep Submit</button>
              <button id="alertBtn" onclick="alert('Action confirmed!')">Show Alert</button>
              <div id="out"></div>
            </div></div></div></div></div></div></div></div></div></div></div></div></div></div>
            <div id="shadowHost"></div>
            <script>
              const host = document.getElementById('shadowHost');
              const sr = host.attachShadow({ mode: 'open' });
              const shadowBtn = document.createElement('button');
              shadowBtn.id = 'shadowBtn';
              shadowBtn.textContent = 'Shadow Action';
              shadowBtn.addEventListener('click', () => { document.body.dataset.shadowClicked = '1'; });
              sr.appendChild(shadowBtn);
              document.addEventListener('keydown', (e) => { if (e.key === 'Escape') document.body.dataset.escPressed = '1'; });
            </script>
          </body>
        </html>
        """
        try await tab.loadHTML(html, baseURL: URL(string: "https://example.test/guide"))

        // 1. Official Mozilla Readability extracts clean Markdown
        let readRaw = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(BrowserUseJS.readBody, arguments: ["maxChars": 10_000])
        } as? String
        let readStr = try #require(readRaw)
        let readJSON = try #require(JSONSerialization.jsonObject(with: Data(readStr.utf8)) as? [String: Any])
        let markdown = try #require(readJSON["markdown"] as? String)
        #expect(readJSON["source"] as? String == "mozilla_readability")
        #expect(markdown.contains("Production Engineering Guide"))
        #expect(markdown.contains("**Mozilla Readability**"))
        #expect(markdown.contains("let answer = 42"))

        // 2. Snapshot finds 14-level deep controls + Shadow DOM button with ZERO DOM attribute mutation
        let snapRaw = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(BrowserUseJS.snapshotBody, arguments: ["scope": "full"])
        } as? String
        let snapStr = try #require(snapRaw)
        let snapJSON = try #require(JSONSerialization.jsonObject(with: Data(snapStr.utf8)) as? [String: Any])
        let snapText = try #require(snapJSON["snapshot"] as? String)
        #expect(snapText.contains("Deep Submit"))
        #expect(snapText.contains("Shadow Action"))
        #expect(!snapText.contains("sel=\""))

        // Verify zero `data-mh-ref` DOM mutation occurred
        let mutatedCount = try await tab.callIsolatedJS("return document.querySelectorAll('[data-mh-ref]').length;") as? Int
        #expect(mutatedCount == 0)

        let lines = snapText.components(separatedBy: "\n")
        let selectRef = try #require(Self.extractShortRef(from: lines.first { $0.contains("- select") && $0.contains("Plan Tier") }))
        let inputRef = try #require(Self.extractShortRef(from: lines.first { $0.contains("Your name") }))
        let deepBtnRef = try #require(Self.extractShortRef(from: lines.first { $0.contains("Deep Submit") }))
        let shadowBtnRef = try #require(Self.extractShortRef(from: lines.first { $0.contains("Shadow Action") }))
        let alertBtnRef = try #require(Self.extractShortRef(from: lines.first { $0.contains("Show Alert") }))

        // 3. Test select, type, click (deep + shadow), press_key, wait(selector), and dialog drain
        _ = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(
                BrowserUseJS.selectBody,
                arguments: ["ref": selectRef, "selector": "", "value": "", "label": "Pro Plan"]
            )
        }
        _ = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(
                BrowserUseJS.typeBody,
                arguments: ["ref": inputRef, "selector": "", "text": "Antigravity", "clear": true, "submit": false]
            )
        }
        _ = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(
                BrowserUseJS.clickBody,
                arguments: ["ref": deepBtnRef, "selector": "", "coordX": NSNull(), "coordY": NSNull()]
            )
        }
        _ = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(
                BrowserUseJS.clickBody,
                arguments: ["ref": shadowBtnRef, "selector": "", "coordX": NSNull(), "coordY": NSNull()]
            )
        }
        _ = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(
                BrowserUseJS.pressKeyBody,
                arguments: ["key": "Escape", "ref": "", "selector": ""]
            )
        }
        let waitRaw = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(
                BrowserUseJS.waitBody,
                arguments: ["kind": "selector", "value": "#asyncBadge", "timeoutSeconds": 3]
            )
        } as? String
        #expect(waitRaw?.contains("\"matched\":true") == true)

        let outText = try await tab.callIsolatedJS("return document.getElementById('out').innerText;") as? String
        #expect(outText == "Hello Antigravity (pro)")
        let shadowClicked = try await tab.callIsolatedJS("return document.body.dataset.shadowClicked;") as? String
        #expect(shadowClicked == "1")
        let escPressed = try await tab.callIsolatedJS("return document.body.dataset.escPressed;") as? String
        #expect(escPressed == "1")

        // 4. Intercepted JS alert is drained and surfaced instead of silently swallowed
        _ = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(
                BrowserUseJS.clickBody,
                arguments: ["ref": alertBtnRef, "selector": "", "coordX": NSNull(), "coordY": NSNull()]
            )
        }
        let dialogs = tab.drainInterceptedDialogs()
        #expect(dialogs.count == 1)
        #expect(dialogs[0].contains("Action confirmed!"))
        #expect(tab.drainInterceptedDialogs().isEmpty)
    }

    @Test("BrowserTabPoolRegistry is injectable and isolated per test; WebToolsSettingsStore persists settings and Redactor keys")
    func webToolsSettingsStorePersistenceAndRedaction() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mh-web-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let url = tempDir.appendingPathComponent("web_tools.json")
        let vault = EphemeralVault()
        let redactor = try Redactor()
        let store = WebToolsSettingsStore(storageURL: url, secretVault: vault, redactor: redactor)

        let updated = try await store.update {
            $0.searchProvider = .tavily
            $0.allowLoopbackAccess = true
            $0.browserUseEnabled = false
        }
        #expect(updated.searchProvider == .tavily)
        // Loopback access is hard-disabled by policy even if a caller attempts to enable it.
        #expect(!updated.allowLoopbackAccess)
        #expect(!updated.browserUseEnabled)

        try await store.saveAPIKey("tvly-super-secret-123456", for: .tavily)
        let status = await store.apiKeyStatusByProvider()
        #expect(status[.tavily] == true)
        #expect(!redactor.redact("key=tvly-super-secret-123456").contains("tvly-super-secret-123456"))

        let reloaded = WebToolsSettingsStore(storageURL: url, secretVault: vault, redactor: redactor)
        #expect(reloaded.currentSnapshot.searchProvider == .tavily)
        #expect(!reloaded.currentSnapshot.browserUseEnabled)

        try await store.deleteAPIKey(for: .tavily)
        let afterDelete = await store.apiKeyStatusByProvider()
        #expect(afterDelete[.tavily] == false)
    }

    @Test("Real WKWebView fixes: <br> newlines, single-submit on prevented Enter, Readability global fallback, and fast SSRF cancel")
    @MainActor
    func realWKWebViewReliabilityFixes() async throws {
        let tab = AgentBrowserTab(
            id: 9,
            sessionID: SessionID(),
            userAgentProfile: .desktopSafari,
            customUserAgent: "",
            allowLoopback: false,
            websiteDataStore: .nonPersistent()
        )
        defer { tab.tearDown() }

        let html = """
        <!DOCTYPE html>
        <html>
          <head><title>Reliability Test</title></head>
          <body>
            <main>
              <p>Line One<br>Line Two</p>
              <form id="demoForm" onsubmit="event.preventDefault(); document.body.dataset.submitCount = String((parseInt(document.body.dataset.submitCount || '0', 10)) + 1);">
                <input id="q" type="text" />
              </form>
            </main>
            <script>
              document.body.dataset.submitCount = '0';
              document.getElementById('q').addEventListener('keydown', (e) => {
                if (e.key === 'Enter') {
                  e.preventDefault();
                  document.body.dataset.submitCount = String((parseInt(document.body.dataset.submitCount || '0', 10)) + 1);
                }
              });
            </script>
          </body>
        </html>
        """
        try await tab.loadHTML(html, baseURL: URL(string: "https://example.test/reliability"))

        // 1. <br> must render as newline instead of being swallowed by SKIP_TAGS
        let readRaw = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(BrowserUseJS.readBody, arguments: ["maxChars": 4000])
        } as? String
        let readStr = try #require(readRaw)
        let readJSON = try #require(JSONSerialization.jsonObject(with: Data(readStr.utf8)) as? [String: Any])
        let md = try #require(readJSON["markdown"] as? String)
        #expect(md.contains("Line One\nLine Two"))

        // 2. type(submit: true) respects keydown.preventDefault() and avoids double submit
        _ = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(
                BrowserUseJS.typeBody,
                arguments: ["ref": "", "selector": "#q", "text": "hello", "clear": true, "submit": true]
            )
        }
        let submitCount = try await tab.callIsolatedJS("return parseInt(document.body.dataset.submitCount || '0', 10);") as? Int
        #expect(submitCount == 1)

        // 3. Fallback ensureEngineBody exposes globalThis.Readability globally inside callAsyncJavaScript
        _ = try await tab.callIsolatedJS("delete globalThis.Readability; delete globalThis.__mhBrowser; return true;")
        _ = try await tab.withExclusiveAccess {
            try await tab.callEngineJSUnlocked(BrowserUseJS.readBody, arguments: ["maxChars": 4000])
        }
        let hasGlobalReadability = try await tab.callIsolatedJS("return typeof globalThis.Readability === 'function';") as? Bool
        #expect(hasGlobalReadability == true)

        // 4. Policy-blocked main-frame navigation fails immediately instead of hanging until timeout
        let startedAt = Date()
        do {
            try await tab.navigate(to: URL(string: "http://169.254.169.254/latest/meta-data/")!, timeoutSeconds: 15)
            Issue.record("Expected SSRF-blocked URL to fail navigation")
        } catch let error as ModelRecoverableError {
            #expect(error.code == "ssrf_blocked")
            #expect(Date().timeIntervalSince(startedAt) < 5.0)
        }
    }

    private static func extractShortRef(from line: String?) -> String? {
        guard let line,
              let range = line.range(of: #"\[(e\d+)\]"#, options: .regularExpression) else {
            return nil
        }
        return String(line[range])
            .replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")
    }
}

private actor EphemeralVault: SecretVault {
    private var storage: [String: String] = [:]

    func setSecret(_ value: String, forKey key: String) async throws {
        storage[key] = value
    }

    func secret(forKey key: String) async throws -> String? {
        storage[key]
    }

    func deleteSecret(forKey key: String) async throws {
        storage.removeValue(forKey: key)
    }

    func allKeys() async throws -> [String] {
        storage.keys.sorted()
    }

    func allSecretValues() async throws -> [String] {
        Array(storage.values)
    }
}
