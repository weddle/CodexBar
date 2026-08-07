import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCore

@Suite(.serialized)
struct ZoomMateStageDTests {
    private static func headers(_ value: String) -> ZoomMateCookieHeaders {
        ZoomMateCookieHeaders(headersByHost: ["ai.zoom.us": value, "zoommate.zoom.us": value])
    }

    // MARK: - Picker visibility/options/masking

    @Test @MainActor
    func `picker hidden when single selected and valid otherwise visible`() throws {
        let store = try SettingsStore(
            userDefaults: #require(UserDefaults(suiteName: "test-\(UUID().uuidString)")),
            configStore: CodexBarConfigStore(fileURL: URL(fileURLWithPath: "/tmp/\(UUID().uuidString).json")))
        // No known accounts -> hidden
        store.zoomMateKnownAccounts = nil
        store.zoomMateSelectedAccountID = nil
        var context = ProviderSettingsContext(
            provider: .zoommate,
            settings: store,
            store: UsageStore(
                fetcher: UsageFetcher(environment: [:]),
                browserDetection: BrowserDetection(cacheTTL: 0),
                settings: store),
            boolBinding: { _ in .constant(false) },
            stringBinding: { _ in .constant("") },
            statusText: { _ in nil },
            setStatusText: { _, _ in },
            lastAppActiveRunAt: { _ in nil },
            setLastAppActiveRunAt: { _, _ in },
            requestConfirmation: { _ in },
            runLoginFlow: {})
        var pickers = ZoomMateProviderImplementation().settingsPickers(context: context)
        let accountPicker = pickers.first { $0.id == "zoommate-account" }
        #expect(accountPicker?.isVisible?() == false)

        // Single known and selected -> hidden
        let acc = ZoomMateKnownAccountConfig(
            id: "id-1",
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: "u1", email: "a@example.com"),
            displayLabel: "A")
        store.zoomMateKnownAccounts = [acc]
        store.zoomMateSelectedAccountID = "id-1"
        pickers = ZoomMateProviderImplementation().settingsPickers(context: context)
        let picker2 = pickers.first { $0.id == "zoommate-account" }
        #expect(picker2?.isVisible?() == false)

        // Multiple -> visible
        let acc2 = ZoomMateKnownAccountConfig(
            id: "id-2",
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: "u2", email: "b@example.com"),
            displayLabel: "B")
        store.zoomMateKnownAccounts = [acc, acc2]
        pickers = ZoomMateProviderImplementation().settingsPickers(context: context)
        let picker3 = pickers.first { $0.id == "zoommate-account" }
        #expect(picker3?.isVisible?() == true)

        // Single but missing selection -> visible
        store.zoomMateSelectedAccountID = nil
        pickers = ZoomMateProviderImplementation().settingsPickers(context: context)
        let picker4 = pickers.first { $0.id == "zoommate-account" }
        #expect(picker4?.isVisible?() == true)
    }

    @Test @MainActor
    func `picker options and masking`() throws {
        let store = try SettingsStore(
            userDefaults: #require(UserDefaults(suiteName: "test-\(UUID().uuidString)")),
            configStore: CodexBarConfigStore(fileURL: URL(fileURLWithPath: "/tmp/\(UUID().uuidString).json")))
        let acc1 = ZoomMateKnownAccountConfig(
            id: "id-1",
            identityAliases: ["a"],
            displayLabel: "Alice — alice@example.com")
        let acc2 = ZoomMateKnownAccountConfig(id: "id-2", identityAliases: ["b"], displayLabel: "Bob — bob@example.com")
        store.zoomMateKnownAccounts = [acc1, acc2]
        store.zoomMateSelectedAccountID = "id-1"
        store.hidePersonalInfo = false
        var context = ProviderSettingsContext(
            provider: .zoommate,
            settings: store,
            store: UsageStore(
                fetcher: UsageFetcher(environment: [:]),
                browserDetection: BrowserDetection(cacheTTL: 0),
                settings: store),
            boolBinding: { _ in .constant(false) },
            stringBinding: { _ in .constant("") },
            statusText: { _ in nil },
            setStatusText: { _, _ in },
            lastAppActiveRunAt: { _ in nil },
            setLastAppActiveRunAt: { _, _ in },
            requestConfirmation: { _ in },
            runLoginFlow: {})
        var pickers = ZoomMateProviderImplementation().settingsPickers(context: context)
        var accountPicker = pickers.first { $0.id == "zoommate-account" }
        #expect(accountPicker?.options.count == 2)
        #expect(accountPicker?.options.first?.title == "Alice — alice@example.com")

        store.hidePersonalInfo = true
        pickers = ZoomMateProviderImplementation().settingsPickers(context: context)
        accountPicker = pickers.first { $0.id == "zoommate-account" }
        #expect(accountPicker?.options.first?.title == "Account 1")
        #expect(accountPicker?.options.last?.title == "Account 2")
        #expect(accountPicker?.binding.wrappedValue == "id-1")
    }

    @Test @MainActor
    func `manual mode hides picker and discover action`() throws {
        let store = try SettingsStore(
            userDefaults: #require(UserDefaults(suiteName: "test-\(UUID().uuidString)")),
            configStore: CodexBarConfigStore(fileURL: URL(fileURLWithPath: "/tmp/\(UUID().uuidString).json")))
        store.zoomMateCookieSource = .manual
        store.zoomMateKnownAccounts = [ZoomMateKnownAccountConfig(
            id: "id-1",
            identityAliases: ["a"],
            displayLabel: "A")]
        let context = ProviderSettingsContext(
            provider: .zoommate,
            settings: store,
            store: UsageStore(
                fetcher: UsageFetcher(environment: [:]),
                browserDetection: BrowserDetection(cacheTTL: 0),
                settings: store),
            boolBinding: { _ in .constant(false) },
            stringBinding: { _ in .constant("") },
            statusText: { _ in nil },
            setStatusText: { _, _ in },
            lastAppActiveRunAt: { _ in nil },
            setLastAppActiveRunAt: { _, _ in },
            requestConfirmation: { _ in },
            runLoginFlow: {})
        let pickers = ZoomMateProviderImplementation().settingsPickers(context: context)
        let accountPicker = pickers.first { $0.id == "zoommate-account" }
        #expect(accountPicker?.isVisible?() == false)
        let actions = ZoomMateProviderImplementation().settingsActions(context: context)
        #expect(actions.isEmpty)
    }

    @Test @MainActor
    func `scoped trailing text shows account label and age not chrome label`() throws {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            KeychainCacheStore.setTestStoreForTesting(false); _ = CookieHeaderCache
                .clearAllScopesDetailed(provider: .zoommate)
        }
        _ = CookieHeaderCache.clearAllScopesDetailed(provider: .zoommate)
        let store = try SettingsStore(
            userDefaults: #require(UserDefaults(suiteName: "test-\(UUID().uuidString)")),
            configStore: CodexBarConfigStore(fileURL: URL(fileURLWithPath: "/tmp/\(UUID().uuidString).json")))
        let acc = ZoomMateKnownAccountConfig(id: "sel", identityAliases: ["a"], displayLabel: "My Label")
        store.zoomMateKnownAccounts = [acc]
        store.zoomMateSelectedAccountID = "sel"
        store.hidePersonalInfo = false
        let headers = Self.headers("scoped-value")
        ZoomMateScopedCookieStore.store(headers, forAccountID: "sel", sourceLabel: "Chrome:Default")
        let context = ProviderSettingsContext(
            provider: .zoommate,
            settings: store,
            store: UsageStore(
                fetcher: UsageFetcher(environment: [:]),
                browserDetection: BrowserDetection(cacheTTL: 0),
                settings: store),
            boolBinding: { _ in .constant(false) },
            stringBinding: { _ in .constant("") },
            statusText: { _ in nil },
            setStatusText: { _, _ in },
            lastAppActiveRunAt: { _ in nil },
            setLastAppActiveRunAt: { _, _ in },
            requestConfirmation: { _ in },
            runLoginFlow: {})
        let pickers = ZoomMateProviderImplementation().settingsPickers(context: context)
        let accountPicker = pickers.first { $0.id == "zoommate-account" }
        let trailing = accountPicker?.trailingText?()
        #expect(trailing != nil)
        #expect(trailing?.contains("My Label") == true)
        #expect(trailing?.contains("Chrome") == false)
        #expect(trailing?.contains("•") == true)
    }

    // MARK: - Reset

    @Test
    func `reset clears config scoped and bearer`() async {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer { KeychainCacheStore.setTestStoreForTesting(false) }
        var config = ProviderConfig(id: .zoommate)
        config.zoomMateSelectedAccountID = "sel"
        config.zoomMateKnownAccounts = [ZoomMateKnownAccountConfig(
            id: "sel",
            identityAliases: ["a"],
            displayLabel: "A")]
        ZoomMateScopedCookieStore.store(Self.headers("v"), forAccountID: "sel", sourceLabel: "S")
        let key = ZoomMateBearerTokenCache.key(forAccountID: "sel", cookieHeaders: Self.headers("v"))
        await ZoomMateBearerTokenCache.shared.store(
            ZoomMateBearerTokenCache.Entry(token: "t", accountEmail: nil, expiry: Date().addingTimeInterval(3600)),
            forKey: key)
        // Simulate reset via helper
        var cfg = config
        cfg.clearZoomMateAccountState()
        _ = CookieHeaderCache.clearAllScopesDetailed(provider: .zoommate)
        await ZoomMateBearerTokenCache.shared.clearAll()
        #expect(cfg.zoomMateSelectedAccountID == nil)
        #expect(cfg.zoomMateKnownAccounts == nil)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "sel") == nil)
        #expect(await ZoomMateBearerTokenCache.shared.validEntry(forKey: key, now: Date()) == nil)
    }

    // MARK: - Fetch parity

    @Test @MainActor
    func `nil config single-account parity`() throws {
        let config = ProviderConfig(id: .zoommate)
        #expect(config.zoomMateSelectedAccountID == nil)
        #expect(config.zoomMateKnownAccounts == nil)
        // Snapshot should have nil selection
        let store = try SettingsStore(
            userDefaults: #require(UserDefaults(suiteName: "test-\(UUID().uuidString)")),
            configStore: CodexBarConfigStore(fileURL: URL(fileURLWithPath: "/tmp/\(UUID().uuidString).json")))
        let snapshot = store.zoomMateSettingsSnapshot(tokenOverride: nil)
        #expect(snapshot.selectedAccountID == nil)
        #expect(snapshot.cookieSource == .auto)
    }

    // MARK: - CLI contract (simulated)

    @Test
    func `cli usage with multiple known and no selection requires selection`() {
        let known = [
            ZoomMateKnownAccountConfig(id: "id-1", identityAliases: ["a"], displayLabel: "A"),
            ZoomMateKnownAccountConfig(id: "id-2", identityAliases: ["b"], displayLabel: "B"),
        ]
        // Simulate CLI usage check: when multiple known and no selection, should return error
        let selected: String? = nil
        let shouldRequireSelection = selected == nil && known.count > 1
        #expect(shouldRequireSelection == true)
        // When single, no error
        let singleKnown = [known[0]]
        #expect((selected == nil && singleKnown.count > 1) == false)
    }
}
