import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import Observation
import WebKit

// MARK: - Pure Global Eviction Planner (Unit-Testable Without WebKit)

struct BrowserPoolTabMeta: Equatable, Sendable {
    let poolKey: String
    let tabID: Int
    let inUse: Bool
    let lastActivityDate: Date
}

enum BrowserGlobalEvictionDecision: Equatable, Sendable {
    case slotAvailable
    case evictIdle(poolKey: String, tabID: Int)
    case preemptBusy(poolKey: String, tabID: Int)
    case denied
}

enum BrowserGlobalEvictionPlanner: Sendable {
    /// Selects a victim tab in a sibling pool when `totalTabs >= globalCap`.
    /// Prefers the oldest idle (`!inUse`) sibling tab; falls back to the oldest busy sibling tab.
    static func planSlotRequest(
        requesterPoolKey: String,
        allTabs: [BrowserPoolTabMeta],
        globalCap: Int
    ) -> BrowserGlobalEvictionDecision {
        if allTabs.count < globalCap {
            return .slotAvailable
        }
        let siblings = allTabs.filter { $0.poolKey != requesterPoolKey }
        if let oldestIdle = siblings
            .filter({ !$0.inUse })
            .min(by: { $0.lastActivityDate < $1.lastActivityDate }) {
            return .evictIdle(poolKey: oldestIdle.poolKey, tabID: oldestIdle.tabID)
        }
        if let oldestBusy = siblings
            .min(by: { $0.lastActivityDate < $1.lastActivityDate }) {
            return .preemptBusy(poolKey: oldestBusy.poolKey, tabID: oldestBusy.tabID)
        }
        return .denied
    }
}

// MARK: - Per-Session Browser Tab Pool

/// Owns up to `maxTabsPerSession` live `AgentBrowserTab` instances for one Agent session and tracks
/// active agent automation state plus user Take Over / Hand Back control.
@MainActor
@Observable
final class BrowserTabPool {
    static let maxTabsPerSession = 3

    let sessionID: SessionID
    private(set) var tabs: [AgentBrowserTab] = []
    var selectedTabID: Int?
    private(set) var activeAgentActivity: String?
    private(set) var lastVisualActivityDate: Date?
    var isTakeoverActive: Bool = false
    private(set) var preemptedURLsByTabID: [Int: String] = [:]

    private var nextTabID: Int = 1
    private let settingsProvider: any WebToolsSettingsProviding
    private let ephemeralDataStore: WKWebsiteDataStore = .nonPersistent()
    private weak var registry: BrowserTabPoolRegistry?

    init(
        sessionID: SessionID,
        settingsProvider: any WebToolsSettingsProviding,
        registry: BrowserTabPoolRegistry? = nil
    ) {
        self.sessionID = sessionID
        self.settingsProvider = settingsProvider
        self.registry = registry
    }

    var activeTab: AgentBrowserTab? {
        if let selectedTabID, let match = tabs.first(where: { $0.id == selectedTabID }) {
            return match
        }
        return tabs.first
    }

    var hasLiveTabs: Bool {
        !tabs.isEmpty
    }

    var activeDisplayHost: String {
        guard let tab = activeTab else {
            return String(localized: "Live Browser")
        }
        if let url = URL(string: tab.currentURL), let host = url.host, !host.isEmpty {
            return host
        }
        if !tab.pageTitle.isEmpty {
            return tab.pageTitle
        }
        return String(localized: "Live Browser")
    }

    func setAgentActivity(_ label: String?) {
        activeAgentActivity = label
        if label != nil {
            lastVisualActivityDate = Date()
        }
    }

    func markVisualActivity() {
        lastVisualActivityDate = Date()
    }

    func selectTab(id: Int) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        selectedTabID = id
    }

    /// Resolves the active `WKWebsiteDataStore` dynamically from the latest user setting:
    /// - Persistent ON -> `.default()` (shared sign-in across sessions, clearable from Settings)
    /// - Persistent OFF -> session-scoped `.nonPersistent()`
    private func resolveWebsiteDataStore(persistCookies: Bool) -> WKWebsiteDataStore {
        persistCookies ? .default() : ephemeralDataStore
    }

    @discardableResult
    func createTab(initialURL: URL? = nil) throws -> AgentBrowserTab {
        if tabs.count >= Self.maxTabsPerSession {
            if let victim = tabs
                .filter({ !$0.inUse })
                .min(by: { $0.lastActivityDate < $1.lastActivityDate }) {
                closeTab(id: victim.id)
            } else {
                throw ModelRecoverableError(
                    code: "tab_limit_reached",
                    message: "This session already has the maximum of \(Self.maxTabsPerSession) active browser tabs. Close a tab first using close_tab."
                )
            }
        }

        if let registry, !registry.requestSlot(for: self) {
            throw ModelRecoverableError(
                code: "global_tab_limit_reached",
                message: "Process-wide browser tab limit (\(BrowserTabPoolRegistry.globalTabCap)) reached. Close an unused tab and retry."
            )
        }

        let settings = settingsProvider.currentWebToolsSettings()
        let tab = AgentBrowserTab(
            id: nextTabID,
            sessionID: sessionID,
            userAgentProfile: settings.defaultUserAgent,
            customUserAgent: settings.customUserAgent,
            allowLoopback: settings.allowLoopbackAccess,
            websiteDataStore: resolveWebsiteDataStore(persistCookies: settings.persistBrowserSessionCookies)
        )
        nextTabID += 1
        tabs.append(tab)
        selectedTabID = tab.id
        registry?.refreshLiveTabCount()
        if let initialURL {
            tab.webView.load(URLRequest(url: initialURL))
        }
        return tab
    }

    func resolveOrCreateTab(requestedID: Int?) throws -> AgentBrowserTab {
        if let requestedID {
            if let existing = tabs.first(where: { $0.id == requestedID }) {
                selectedTabID = existing.id
                return existing
            }
            if let savedURL = preemptedURLsByTabID[requestedID] {
                throw ModelRecoverableError(
                    code: "tab_reclaimed",
                    message: "Tab \(requestedID) was reclaimed under memory pressure (last URL: \(savedURL)). Navigate again or open a new tab."
                )
            }
            throw ModelRecoverableError(
                code: "tab_not_found",
                message: "Tab \(requestedID) does not exist. Call list_tabs to see open tabs."
            )
        }
        if let active = activeTab {
            return active
        }
        return try createTab()
    }

    @discardableResult
    func closeTab(id: Int) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return false }
        let removed = tabs.remove(at: index)
        removed.tearDown()
        if selectedTabID == id {
            selectedTabID = tabs.last?.id
        }
        registry?.refreshLiveTabCount()
        return true
    }

    func evictTabForRegistry(id: Int, saveURLForRetry: Bool) {
        if saveURLForRetry, let tab = tabs.first(where: { $0.id == id }), !tab.currentURL.isEmpty {
            preemptedURLsByTabID[id] = tab.currentURL
        }
        _ = closeTab(id: id)
    }

    @discardableResult
    func evictAllIdleTabs() -> Int {
        let idleIDs = tabs.filter { !$0.inUse }.map(\.id)
        for id in idleIDs {
            _ = closeTab(id: id)
        }
        return idleIDs.count
    }

    func closeAllTabs() {
        let allIDs = tabs.map(\.id)
        for id in allIDs {
            _ = closeTab(id: id)
        }
        activeAgentActivity = nil
        isTakeoverActive = false
    }
}

// MARK: - Process-Wide Browser Tab Pool Registry (Injected via AppContainer)

/// Coordinator bounding total live `WKWebView` tabs across all sessions to avoid
/// iOS WebContent VM exhaustion (`pmap_enter resource shortage` / Jetsam kills).
/// Owned and injected by `AppContainer` (zero global singleton coupling).
@MainActor
@Observable
final class BrowserTabPoolRegistry {
    static let globalTabCap = 6

    private var poolsBySessionID: [SessionID: BrowserTabPool] = [:]
    private(set) var totalLiveTabCount: Int = 0

    init() {}

    func pool(
        for sessionID: SessionID,
        settingsProvider: any WebToolsSettingsProviding
    ) -> BrowserTabPool {
        if let existing = poolsBySessionID[sessionID] {
            return existing
        }
        let pool = BrowserTabPool(
            sessionID: sessionID,
            settingsProvider: settingsProvider,
            registry: self
        )
        poolsBySessionID[sessionID] = pool
        refreshLiveTabCount()
        return pool
    }

    func existingPool(for sessionID: SessionID) -> BrowserTabPool? {
        poolsBySessionID[sessionID]
    }

    /// Observation-friendly lookup allowing SwiftUI overlays to react automatically the moment
    /// `browser_use` opens the first tab for a session, with zero eager allocation.
    func observablePool(for sessionID: SessionID) -> BrowserTabPool? {
        poolsBySessionID[sessionID]
    }

    func requestSlot(for requester: BrowserTabPool) -> Bool {
        let allMeta = poolsBySessionID.flatMap { sessionID, pool in
            pool.tabs.map {
                BrowserPoolTabMeta(
                    poolKey: sessionID.uuidString,
                    tabID: $0.id,
                    inUse: $0.inUse,
                    lastActivityDate: $0.lastActivityDate
                )
            }
        }
        let decision = BrowserGlobalEvictionPlanner.planSlotRequest(
            requesterPoolKey: requester.sessionID.uuidString,
            allTabs: allMeta,
            globalCap: Self.globalTabCap
        )
        switch decision {
        case .slotAvailable:
            return true
        case .evictIdle(let poolKey, let tabID):
            if let sid = SessionID(uuidString: poolKey), let target = poolsBySessionID[sid] {
                target.evictTabForRegistry(id: tabID, saveURLForRetry: false)
                refreshLiveTabCount()
                return true
            }
            return false
        case .preemptBusy(let poolKey, let tabID):
            if let sid = SessionID(uuidString: poolKey), let target = poolsBySessionID[sid] {
                target.evictTabForRegistry(id: tabID, saveURLForRetry: true)
                refreshLiveTabCount()
                return true
            }
            return false
        case .denied:
            return false
        }
    }

    @discardableResult
    func evictAllIdleForMemoryWarning() -> Int {
        var total = 0
        for pool in poolsBySessionID.values {
            total += pool.evictAllIdleTabs()
        }
        refreshLiveTabCount()
        return total
    }

    func releaseSession(_ sessionID: SessionID) {
        if let pool = poolsBySessionID.removeValue(forKey: sessionID) {
            pool.closeAllTabs()
        }
        WebViewPlacement.shared.sessionDeleted(sessionID.uuidString)
        refreshLiveTabCount()
    }

    func clearAllSessions() {
        for (sid, pool) in poolsBySessionID {
            pool.closeAllTabs()
            WebViewPlacement.shared.sessionDeleted(sid.uuidString)
        }
        poolsBySessionID.removeAll()
        refreshLiveTabCount()
    }

    /// Clears all persistent cookies, caches, and site storage from `WKWebsiteDataStore.default()`.
    func clearPersistentWebsiteData() async {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await store.removeData(ofTypes: types, modifiedSince: .distantPast)
    }

    func refreshLiveTabCount() {
        totalLiveTabCount = poolsBySessionID.values.reduce(0) { $0 + $1.tabs.count }
    }
}
