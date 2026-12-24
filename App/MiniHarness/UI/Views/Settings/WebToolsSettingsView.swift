import MiniAgentCore
import SwiftUI

/// Settings subpage for configuring built-in `web_search`, `web_fetch`, and `browser_use`
/// switches, search provider credentials (Keychain), and in-app WebView policies.
struct WebToolsSettingsView: View {
    @Bindable var viewModel: SettingsAndDiagnosticsViewModel

    @State private var apiKeyDraft: String = ""
    @State private var searXNGURLDraft: String = ""
    @State private var customUADraft: String = ""

    private var settings: WebToolsRuntimeSettings {
        viewModel.webToolsSettings
    }

    private var activeProvider: WebSearchProviderKind {
        settings.searchProvider
    }

    private var hasConfiguredKeyForActiveProvider: Bool {
        viewModel.webSearchAPIKeyConfiguredByProvider[activeProvider] == true
    }

    var body: some View {
        List {
            // MARK: Tool Switches
            Section {
                Toggle(
                    String(localized: "Web Search"),
                    isOn: Binding(
                        get: { settings.webSearchEnabled },
                        set: { enabled in
                            Task {
                                await viewModel.updateWebToolsSettings { $0.webSearchEnabled = enabled }
                            }
                        }
                    )
                )

                Toggle(
                    String(localized: "Web Fetch"),
                    isOn: Binding(
                        get: { settings.webFetchEnabled },
                        set: { enabled in
                            Task {
                                await viewModel.updateWebToolsSettings { $0.webFetchEnabled = enabled }
                            }
                        }
                    )
                )

                Toggle(
                    String(localized: "In-App Browser"),
                    isOn: Binding(
                        get: { settings.browserUseEnabled },
                        set: { enabled in
                            Task {
                                await viewModel.updateWebToolsSettings { $0.browserUseEnabled = enabled }
                            }
                        }
                    )
                )
            } header: {
                Text("Built-in Web Tools")
            }

            // MARK: Search Engine Configuration
            Section {
                Picker(
                    String(localized: "Search Provider"),
                    selection: Binding(
                        get: { settings.searchProvider },
                        set: { provider in
                            apiKeyDraft = ""
                            Task {
                                await viewModel.updateWebToolsSettings { $0.searchProvider = provider }
                            }
                        }
                    )
                ) {
                    ForEach(WebSearchProviderKind.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }

                if activeProvider.requiresAPIKey {
                    HStack {
                        SecureField(
                            hasConfiguredKeyForActiveProvider
                                ? String(localized: "API Key stored in Keychain (enter to replace)")
                                : String(localized: "Enter API Key"),
                            text: $apiKeyDraft
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                        Button(String(localized: "Save")) {
                            let value = apiKeyDraft
                            apiKeyDraft = ""
                            Task {
                                await viewModel.saveWebSearchAPIKey(value, for: activeProvider)
                            }
                        }
                        .disabled(apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if hasConfiguredKeyForActiveProvider {
                        HStack {
                            Label(String(localized: "Keychain API Key Configured"), systemImage: "checkmark.shield.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                            Spacer()
                            Button(String(localized: "Remove Key"), role: .destructive) {
                                Task {
                                    await viewModel.deleteWebSearchAPIKey(for: activeProvider)
                                }
                            }
                            .font(.caption)
                        }
                    }
                } else if activeProvider == .searXNG {
                    HStack {
                        TextField(String(localized: "https://searx.example.com"), text: $searXNGURLDraft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        Button(String(localized: "Save")) {
                            let url = searXNGURLDraft
                            Task {
                                await viewModel.updateWebToolsSettings { $0.searXNGBaseURL = url }
                            }
                        }
                    }
                }

                if activeProvider != .duckDuckGoFallback {
                    Toggle(
                        String(localized: "Fallback to DuckDuckGo when unconfigured"),
                        isOn: Binding(
                            get: { settings.allowDuckDuckGoFallback },
                            set: { enabled in
                                Task {
                                    await viewModel.updateWebToolsSettings { $0.allowDuckDuckGoFallback = enabled }
                                }
                            }
                        )
                    )
                }

                LiquidGlassGroupContainer(spacing: 8) {
                    Button {
                        Task { await viewModel.testWebSearchConnection() }
                    } label: {
                        HStack(spacing: 7) {
                            if viewModel.isTestingWebSearch {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(settings.webSearchEnabled ? Color.accentColor : ChatTheme.tertiaryText)
                            }
                            Text("Test Search")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(settings.webSearchEnabled ? ChatTheme.primaryText : ChatTheme.tertiaryText)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 8)
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                    .disabled(viewModel.isTestingWebSearch || !settings.webSearchEnabled)
                }
                .padding(.vertical, 2)

                if let testResult = viewModel.webSearchTestResult {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: testResult.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(testResult.ok ? .green : .red)
                        Text(testResult.message)
                            .font(.caption)
                            .foregroundStyle(testResult.ok ? Color.secondary : Color.red)
                    }
                }
            } header: {
                Text("Web Search Provider")
            }

            // MARK: In-App Browser Settings
            Section {
                Picker(
                    String(localized: "Default User-Agent"),
                    selection: Binding(
                        get: { settings.defaultUserAgent },
                        set: { ua in
                            Task {
                                await viewModel.updateWebToolsSettings { $0.defaultUserAgent = ua }
                            }
                        }
                    )
                ) {
                    ForEach(WebBrowserUserAgentProfile.allCases) { profile in
                        Text(profile.displayName).tag(profile)
                    }
                }

                if settings.defaultUserAgent == .custom {
                    HStack {
                        TextField(String(localized: "Custom User-Agent"), text: $customUADraft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button(String(localized: "Save")) {
                            let ua = customUADraft
                            Task {
                                await viewModel.updateWebToolsSettings { $0.customUserAgent = ua }
                            }
                        }
                    }
                }

                Toggle(
                    String(localized: "Persist Browser Cookies"),
                    isOn: Binding(
                        get: { settings.persistBrowserSessionCookies },
                        set: { enabled in
                            Task {
                                await viewModel.updateWebToolsSettings { $0.persistBrowserSessionCookies = enabled }
                            }
                        }
                    )
                )

                HStack {
                    Text("Active Browser Tabs")
                    Spacer()
                    Text(verbatim: "\(viewModel.liveBrowserTabCount) / \(BrowserTabPoolRegistry.globalTabCap)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Button(role: .destructive) {
                    viewModel.clearAllAgentBrowserTabs()
                } label: {
                    Label(String(localized: "Close All Browser Tabs"), systemImage: "xmark.square")
                }
                .disabled(viewModel.liveBrowserTabCount == 0)

                Button(role: .destructive) {
                    Task {
                        await viewModel.clearPersistentBrowserWebsiteData()
                    }
                } label: {
                    Label(String(localized: "Clear Browser Site Data"), systemImage: "trash")
                }
            } header: {
                Text("In-App Browser")
            } footer: {
                Text("Localhost, private, and cloud metadata IPs are always blocked.")
            }
        }
        .listSectionSpacing(.compact)
        .navigationTitle("Web & Browser Tools")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            searXNGURLDraft = settings.searXNGBaseURL
            customUADraft = settings.customUserAgent
            Task { await viewModel.reloadWebToolsSettings() }
        }
    }
}
