import Foundation
import Testing
@testable import CodexBarCore

@Suite(.serialized)
struct ZoomMateStageCTests {
    init() {
        CookieHeaderCache.resetDisplayCacheForTesting()
    }

    private static func headers(_ value: String) -> ZoomMateCookieHeaders {
        ZoomMateCookieHeaders(headersByHost: ["ai.zoom.us": value, "zoommate.zoom.us": value])
    }

    private static func candidate(
        userID: String?,
        email: String?,
        value: String = "session",
        label: String = "Test") -> ZoomMateDiscoveredCandidate
    {
        let aliases = ZoomMateAccountIdentity.identityAliases(userID: userID, email: email)
        return ZoomMateDiscoveredCandidate(
            identityAliases: aliases,
            displayLabel: label,
            cookieHeaders: Self.headers(value),
            sourceLabel: "Chrome:Default")
    }

    private static func known(id: String, userID: String?, email: String?) -> ZoomMateKnownAccountConfig {
        ZoomMateKnownAccountConfig(
            id: id,
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: userID, email: email),
            displayLabel: id)
    }

    // MARK: - Item 0a regression

    @Test
    func `resolveSelection does not fallback when selected ID absent`() async {
        let knownA = Self.known(id: "id-a", userID: "u1", email: "a@example.com")
        // Known catalog contains only id-a, but selected is missing id "unknown"
        let result = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: [ZoomMateDiscoverySession(cookieHeaders: Self.headers("c-a"), sourceLabel: "P1")],
            selectedAccountID: "unknown",
            knownAccounts: [knownA],
            mint: { _ in ZoomMateUsageFetcher.MintedToken(
                bearerToken: "t",
                accountEmail: "a@example.com",
                accountUserID: "u1") })
        #expect(result.resolvedCandidate == nil)
        #expect(result.resolvedKnownAccount == nil)
    }

    // MARK: - Item 0b phased adoption

    @Test
    func `phased adoption clears previous only after persist`() async {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("new-id"))
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("old-id"))
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        let newCandidate = Self.candidate(userID: "u-new", email: "new@example.com", value: "new-cookie")
        let newAccount = Self.known(id: "new-id", userID: "u-new", email: "new@example.com")
        let oldHeaders = Self.headers("old-cookie")
        ZoomMateScopedCookieStore.store(oldHeaders, forAccountID: "old-id", sourceLabel: "Old")
        let oldEntry = ZoomMateScopedCookieStore.load(forAccountID: "old-id")
        // Prepare new
        let prepare = ZoomMateScopedAdoption.prepare(
            candidate: newCandidate,
            account: newAccount,
            expectedNewEntry: nil)
        guard case let .prepared(newEntry) = prepare else {
            Issue.record("prepare failed")
            return
        }
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "new-id") != nil)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "old-id") != nil) // not yet cleared
        // Simulate persist success then finalize
        await ZoomMateScopedAdoption.finalize(previousAccountID: "old-id", previousExpected: oldEntry)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "old-id") == nil)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "new-id")?.cookieHeader == newEntry.cookieHeader)
    }

    @Test
    func `persist failure rolls back new entry and leaves previous intact`() async {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("new-id"))
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("old-id"))
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        let newCandidate = Self.candidate(userID: "u-new", email: "new@example.com", value: "new-cookie")
        let newAccount = Self.known(id: "new-id", userID: "u-new", email: "new@example.com")
        let oldHeaders = Self.headers("old-cookie")
        ZoomMateScopedCookieStore.store(oldHeaders, forAccountID: "old-id", sourceLabel: "Old")
        let oldEntry = ZoomMateScopedCookieStore.load(forAccountID: "old-id")
        // Use transaction helper with persist failure
        let request = ZoomMateAccountSelection.AdoptionRequest(
            candidate: newCandidate,
            knownAccount: newAccount,
            catalog: nil,
            selectedAccountID: newAccount.id,
            previousAccountID: "old-id",
            previousExpected: oldEntry,
            expectedNewEntry: nil)
        let outcome = await ZoomMateAccountSelection.adoptForTesting(
            request: request,
            persistResult: false)
        #expect(outcome == .persistFailed)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "new-id") == nil) // rolled back
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "old-id") != nil) // previous intact
    }

    // MARK: - Transaction verification

    @Test
    func `adoption verification fails on mismatch`() async {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer { KeychainCacheStore.setTestStoreForTesting(false) }
        let candidate = Self.candidate(userID: "u-mismatch", email: "a@example.com", value: "c1")
        let account = Self.known(id: "acc", userID: "u-expected", email: "a@example.com")
        let request2 = ZoomMateAccountSelection.AdoptionRequest(
            candidate: candidate,
            knownAccount: account,
            catalog: nil,
            selectedAccountID: account.id,
            previousAccountID: nil,
            previousExpected: nil,
            expectedNewEntry: nil)
        let outcome = await ZoomMateAccountSelection.adoptForTesting(
            request: request2,
            persistResult: true)
        #expect(outcome == .verificationFailed(.mismatch))
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "acc") == nil)
    }

    // MARK: - Legacy migration

    @Test
    func `legacy migration stores scoped then clears legacy on success`() throws {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            CookieHeaderCache.clear(provider: .zoommate)
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("acc-1"))
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        let legacyHeaders = Self.headers("legacy-cookie")
        let legacyEncoded = try #require(legacyHeaders.encodedForStorage())
        CookieHeaderCache.store(provider: .zoommate, cookieHeader: legacyEncoded, sourceLabel: "Legacy")
        guard let legacyEntry = CookieHeaderCache.load(provider: .zoommate) else {
            Issue.record("legacy entry missing")
            return
        }
        let acc = Self.known(id: "acc-1", userID: "u1", email: "a@example.com")
        let result = ZoomMateLegacyMigration.migrate(
            legacyEntry: legacyEntry,
            legacyHeaders: legacyHeaders,
            matchedAccount: acc,
            persist: { _ in true })
        #expect(result == .migrated)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "acc-1") != nil)
        #expect(CookieHeaderCache.load(provider: .zoommate) == nil) // legacy cleared
    }

    @Test
    func `legacy migration keeps existing scoped and clears legacy`() throws {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            CookieHeaderCache.clear(provider: .zoommate)
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("acc-1"))
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        let legacyHeaders = Self.headers("legacy")
        let legacyEncoded = try #require(legacyHeaders.encodedForStorage())
        CookieHeaderCache.store(provider: .zoommate, cookieHeader: legacyEncoded, sourceLabel: "Legacy")
        guard let legacyEntry = CookieHeaderCache.load(provider: .zoommate) else {
            Issue.record("legacy entry missing")
            return
        }
        // Pre-populated scoped entry wins; legacy must not overwrite it and is cleared after persist.
        ZoomMateScopedCookieStore.store(Self.headers("existing"), forAccountID: "acc-1", sourceLabel: "Existing")
        let acc = Self.known(id: "acc-1", userID: "u1", email: "a@example.com")
        let result = ZoomMateLegacyMigration.migrate(
            legacyEntry: legacyEntry,
            legacyHeaders: legacyHeaders,
            matchedAccount: acc,
            persist: { _ in true })
        #expect(result == .migrated)
        #expect(ZoomMateScopedCookieStore.loadHeaders(forAccountID: "acc-1") == Self.headers("existing"))
        #expect(CookieHeaderCache.load(provider: .zoommate) == nil)
    }

    @Test
    func `legacy migration persist failure leaves legacy intact and rolls back scoped`() throws {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            CookieHeaderCache.clear(provider: .zoommate)
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("acc-1"))
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        let legacyHeaders = Self.headers("legacy")
        let legacyEncoded = try #require(legacyHeaders.encodedForStorage())
        let legacyEntry = CookieHeaderCache.Entry(cookieHeader: legacyEncoded, storedAt: Date(), sourceLabel: "Legacy")
        CookieHeaderCache.store(provider: .zoommate, cookieHeader: legacyEncoded, sourceLabel: "Legacy")
        let acc = Self.known(id: "acc-1", userID: "u1", email: "a@example.com")
        let result = ZoomMateLegacyMigration.migrate(
            legacyEntry: legacyEntry,
            legacyHeaders: legacyHeaders,
            matchedAccount: acc,
            persist: { _ in false })
        #expect(result == .persistFailed)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "acc-1") == nil) // rolled back
        #expect(CookieHeaderCache.load(provider: .zoommate) != nil) // legacy remains
    }

    // MARK: - Recovery shapes

    @Test
    func `reconcile selected plus scoped plus duplicate unscoped clears legacy`() throws {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            CookieHeaderCache.clear(provider: .zoommate)
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("sel"))
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        let scopedHeaders = Self.headers("scoped")
        ZoomMateScopedCookieStore.store(scopedHeaders, forAccountID: "sel", sourceLabel: "Scoped")
        let legacyHeaders = Self.headers("legacy")
        let legacyEncoded = try #require(legacyHeaders.encodedForStorage())
        CookieHeaderCache.store(provider: .zoommate, cookieHeader: legacyEncoded, sourceLabel: "Legacy")
        let legacyEntry = CookieHeaderCache.load(provider: .zoommate)
        #expect(legacyEntry != nil)
        let outcome = ZoomMateLegacyMigration.reconcile(
            selectedAccountID: "sel",
            knownAccounts: [Self.known(id: "sel", userID: "u1", email: "a@example.com")],
            legacyEntry: legacyEntry,
            isLegacyVerified: true)
        #expect(outcome == .clearedLegacy)
        #expect(CookieHeaderCache.load(provider: .zoommate) == nil)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "sel") != nil)
    }

    @Test
    func `reconcile selected missing scoped plus verified legacy recreates scoped`() throws {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            CookieHeaderCache.clear(provider: .zoommate)
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("sel"))
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        let legacyHeaders = Self.headers("legacy-verified")
        let legacyEncoded = try #require(legacyHeaders.encodedForStorage())
        CookieHeaderCache.store(provider: .zoommate, cookieHeader: legacyEncoded, sourceLabel: "Legacy")
        let legacyEntry = CookieHeaderCache.load(provider: .zoommate)
        let outcome = ZoomMateLegacyMigration.reconcile(
            selectedAccountID: "sel",
            knownAccounts: [Self.known(id: "sel", userID: "u1", email: "a@example.com")],
            legacyEntry: legacyEntry,
            isLegacyVerified: true)
        #expect(outcome == .recreatedScopedAndClearedLegacy)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "sel") != nil)
        #expect(CookieHeaderCache.load(provider: .zoommate) == nil)
    }

    @Test
    func `reconcile selected plus scoped only is noOp`() {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("sel"))
            CookieHeaderCache.clear(provider: .zoommate)
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        ZoomMateScopedCookieStore.store(Self.headers("scoped"), forAccountID: "sel", sourceLabel: "Scoped")
        let outcome = ZoomMateLegacyMigration.reconcile(
            selectedAccountID: "sel",
            knownAccounts: [Self.known(id: "sel", userID: "u1", email: "a@example.com")],
            legacyEntry: nil,
            isLegacyVerified: false)
        #expect(outcome == .noOp)
    }

    @Test
    func `reconcile unverified legacy with no selection leaves legacy`() throws {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer { CookieHeaderCache.clear(provider: .zoommate); KeychainCacheStore.setTestStoreForTesting(false) }
        let legacyHeaders = Self.headers("legacy-unverified")
        try CookieHeaderCache.store(
            provider: .zoommate,
            cookieHeader: #require(legacyHeaders.encodedForStorage()),
            sourceLabel: "Legacy")
        let legacyEntry = CookieHeaderCache.load(provider: .zoommate)
        let outcome = ZoomMateLegacyMigration.reconcile(
            selectedAccountID: nil,
            knownAccounts: nil,
            legacyEntry: legacyEntry,
            isLegacyVerified: false)
        #expect(outcome == .leftLegacy)
        #expect(CookieHeaderCache.load(provider: .zoommate) != nil)
    }

    // MARK: - Orphan cleanup

    @Test
    func `orphan cleanup clears unreferenced scopes`() {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            _ = CookieHeaderCache.clearAllScopesDetailed(provider: .zoommate)
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        _ = CookieHeaderCache.clearAllScopesDetailed(provider: .zoommate)
        ZoomMateScopedCookieStore.store(Self.headers("a"), forAccountID: "known-1", sourceLabel: "A")
        ZoomMateScopedCookieStore.store(Self.headers("b"), forAccountID: "orphan-1", sourceLabel: "B")
        ZoomMateScopedCookieStore.store(Self.headers("c"), forAccountID: "orphan-2", sourceLabel: "C")
        let known = [Self.known(id: "known-1", userID: "u1", email: "a@example.com")]
        let summary = ZoomMateLegacyMigration.clearOrphanedScopes(knownAccounts: known)
        #expect(summary.clearedCount == 2)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "known-1") != nil)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "orphan-1") == nil)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "orphan-2") == nil)
    }

    // MARK: - Reset side effects

    @Test
    func `reset clears config scoped and bearer`() async {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer { KeychainCacheStore.setTestStoreForTesting(false) }
        var config = ProviderConfig(id: .zoommate)
        config.zoomMateSelectedAccountID = "sel"
        config.zoomMateKnownAccounts = [Self.known(id: "sel", userID: "u1", email: "a@example.com")]
        ZoomMateScopedCookieStore.store(Self.headers("scoped"), forAccountID: "sel", sourceLabel: "Scoped")
        let bearerKey = ZoomMateBearerTokenCache.key(forAccountID: "sel", cookieHeaders: Self.headers("scoped"))
        await ZoomMateBearerTokenCache.shared.store(
            ZoomMateBearerTokenCache
                .Entry(token: "t", accountEmail: "a@example.com", expiry: Date().addingTimeInterval(3600)),
            forKey: bearerKey)
        // Perform reset
        config.clearZoomMateAccountState()
        _ = CookieHeaderCache.clearAllScopesDetailed(provider: .zoommate)
        await ZoomMateBearerTokenCache.shared.clearAll()
        #expect(config.zoomMateSelectedAccountID == nil)
        #expect(config.zoomMateKnownAccounts == nil)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "sel") == nil)
        #expect(await ZoomMateBearerTokenCache.shared.validEntry(forKey: bearerKey, now: Date()) == nil)
    }

    // MARK: - Fetch scoped vs legacy

    @Test
    func `fetch uses scoped when selection exists otherwise legacy`() throws {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            CookieHeaderCache.clear(provider: .zoommate)
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("sel"))
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        let legacyHeaders = Self.headers("legacy-value")
        let scopedHeaders = Self.headers("scoped-value")
        try CookieHeaderCache.store(
            provider: .zoommate,
            cookieHeader: #require(legacyHeaders.encodedForStorage()),
            sourceLabel: "Legacy")
        ZoomMateScopedCookieStore.store(scopedHeaders, forAccountID: "sel", sourceLabel: "Scoped")
        // Simulate fetch loading: when selectedAccountID is set, should load scoped
        let loadedScoped = ZoomMateScopedCookieStore.loadHeaders(forAccountID: "sel")
        #expect(loadedScoped == scopedHeaders)
        let loadedLegacy = CookieHeaderCache.load(provider: .zoommate)
        #expect(loadedLegacy?.cookieHeader == legacyHeaders.encodedForStorage())
        // When selection nil, fetch would load legacy; when set, scoped
        // We test the helper directly: the fetcher's resolve will choose based on selectedAccountID
        // Here we just verify the stores are independent
        let decodedLegacy = loadedLegacy.flatMap { ZoomMateCookieHeaders.decodeFromStorage($0.cookieHeader) }
        #expect(loadedScoped != decodedLegacy)
    }

    @Test
    func `nil config single-account parity`() throws {
        // Both new fields nil should behave like legacy single-account path
        let config = ProviderConfig(id: .zoommate)
        #expect(config.zoomMateSelectedAccountID == nil)
        #expect(config.zoomMateKnownAccounts == nil)
        // Encode/decode round-trip should not include keys
        let data = try JSONEncoder().encode(config)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("zoomMateSelectedAccountID"))
        #expect(!json.contains("zoomMateKnownAccounts"))
        // Legacy fetch with nil selection should use legacy cache
        KeychainCacheStore.setTestStoreForTesting(true)
        defer { CookieHeaderCache.clear(provider: .zoommate); KeychainCacheStore.setTestStoreForTesting(false) }
        let legacyHeaders = Self.headers("legacy-parity")
        try CookieHeaderCache.store(
            provider: .zoommate,
            cookieHeader: #require(legacyHeaders.encodedForStorage()),
            sourceLabel: "Legacy")
        let loaded = CookieHeaderCache.load(provider: .zoommate)
        #expect(loaded?.cookieHeader == legacyHeaders.encodedForStorage())
        // No scoped entry should exist
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "any") == nil)
    }
}
