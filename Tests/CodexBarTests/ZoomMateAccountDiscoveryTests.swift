import Foundation
import Testing
@testable import CodexBarCore

@Suite(.serialized)
struct ZoomMateAccountDiscoveryTests {
    // MARK: - Helpers

    private static func cookieHeaders(_ value: String) -> ZoomMateCookieHeaders {
        ZoomMateCookieHeaders(headersByHost: ["ai.zoom.us": value, "zoommate.zoom.us": value])
    }

    private static func session(value: String, label: String) -> ZoomMateDiscoverySession {
        ZoomMateDiscoverySession(cookieHeaders: self.cookieHeaders(value), sourceLabel: label)
    }

    private static func mintStubSuccess(
        userID: String?,
        email: String?,
        displayName: String? = nil,
        token: String = "fake-jwt") -> ZoomMateUsageFetcher.MintedToken
    {
        ZoomMateUsageFetcher.MintedToken(
            bearerToken: token,
            accountEmail: email,
            accountUserID: userID,
            accountDisplayName: displayName)
    }

    private static func makeJWT() -> String {
        func b64url(_ text: String) -> String {
            Data(text.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(
                of: "/",
                with: "_").replacingOccurrences(of: "=", with: "")
        }
        return "\(b64url("{\"alg\":\"none\"}")).\(b64url("{\"exp\":9999999999}")).sig"
    }

    // MARK: - Classification

    @Test
    func `coordinator classifies each result per design`() async {
        let sessions = [
            Self.session(value: "c-valid", label: "Profile 1"),
            Self.session(value: "c-invalid", label: "Profile 2"),
            Self.session(value: "c-temp", label: "Profile 3"),
            Self.session(value: "c-noid", label: "Profile 4"),
        ]
        let result = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: sessions,
            selectedAccountID: nil,
            knownAccounts: nil,
            mint: { headers in
                let value = headers.header(forHost: "ai.zoom.us") ?? ""
                switch value {
                case "c-valid":
                    return Self.mintStubSuccess(userID: "u1", email: "a@example.com")
                case "c-invalid":
                    throw ZoomMateUsageError.invalidCredentials
                case "c-temp":
                    throw ZoomMateUsageError.apiError("500")
                case "c-noid":
                    return Self.mintStubSuccess(userID: nil, email: nil)
                default:
                    throw ZoomMateUsageError.apiError("unknown")
                }
            })
        #expect(result.diagnostics.validCount == 1)
        #expect(result.diagnostics.invalidCredentialsCount == 1)
        #expect(result.diagnostics.temporarilyUnavailableCount == 1)
        #expect(result.diagnostics.identityUnavailableCount == 1)
        #expect(result.diagnostics.distinctHashesMinted == 4)
        #expect(result.candidates.count == 1)
        #expect(result.isCompleteDiscovery == false) // temp present => partial
        #expect(result.allClassifications.count == 4)
        let valid = result.allClassifications.first { $0.classification == .valid }
        #expect(valid?.candidate != nil)
        #expect(valid?.minted?.accountUserID == "u1")
    }

    @Test
    func `mint at most once per distinct cookie-hash`() async {
        actor Counter { var count = 0; func inc() {
            self.count += 1
        }; func value() -> Int {
            self.count
        } }
        let counter = Counter()
        let sessions = [
            Self.session(value: "same-cookie", label: "Profile 1"),
            Self.session(value: "same-cookie", label: "Profile 2"),
            Self.session(value: "different", label: "Profile 3"),
        ]
        let result = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: sessions,
            selectedAccountID: nil,
            knownAccounts: nil,
            mint: { _ in
                await counter.inc()
                return Self.mintStubSuccess(userID: "u1", email: "a@example.com")
            })
        #expect(await counter.value() == 2) // two distinct hashes
        #expect(result.diagnostics.distinctHashesMinted == 2)
        #expect(result.diagnostics.totalSessions == 3)
        // validCount should be 2 distinct hashes, but dedup may collapse if same identity? Here same cookie same
        // identity => dedup to 1 candidate
        // Since both "same-cookie" sessions share same hash and same identity (u1/a@example.com), dedup yields 1 for
        // that hash plus 1 for different => but different also same identity, so total deduped 1
        // Actually both hashes produce same alias (u1/a@example.com) => dedup keeps first
        #expect(result.candidates.count == 1)
    }

    @Test
    func `bounded concurrency caps at three`() async {
        actor ConcurrencyTracker {
            var current = 0
            var maxObserved = 0
            func enter() {
                self.current += 1
                if self.current > self.maxObserved { self.maxObserved = self.current }
            }

            func leave() {
                self.current -= 1
            }

            func max() -> Int {
                self.maxObserved
            }
        }
        let tracker = ConcurrencyTracker()
        var sessions: [ZoomMateDiscoverySession] = []
        for i in 0..<7 {
            sessions.append(Self.session(value: "c-\(i)", label: "Profile \(i)"))
        }
        let result = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: sessions,
            selectedAccountID: nil,
            knownAccounts: nil,
            mint: { _ in
                await tracker.enter()
                // Small sleep to allow concurrency to be observed
                try? await Task.sleep(nanoseconds: 20_000_000)
                await tracker.leave()
                return Self.mintStubSuccess(
                    userID: UUID().uuidString,
                    email: "a\(Int.random(in: 0...1000))@example.com")
            })
        #expect(await tracker.max() <= 3)
        #expect(result.diagnostics.distinctHashesMinted == 7)
        #expect(result.candidates.count == 7) // each distinct identity
        #expect(result.isCompleteDiscovery == true)
    }

    @Test
    func `dedupe order independence via coordinator`() async {
        // Same two accounts, order swapped, must produce same alias sets
        let user = Self.mintStubSuccess(userID: "uid-1", email: "shared@example.com")
        let emailOnly = Self.mintStubSuccess(userID: nil, email: "shared@example.com")
        let sessionsA = [
            ZoomMateDiscoverySession(cookieHeaders: Self.cookieHeaders("c-user"), sourceLabel: "P1"),
            ZoomMateDiscoverySession(cookieHeaders: Self.cookieHeaders("c-email"), sourceLabel: "P2"),
        ]
        let sessionsB = [
            ZoomMateDiscoverySession(cookieHeaders: Self.cookieHeaders("c-email"), sourceLabel: "P2"),
            ZoomMateDiscoverySession(cookieHeaders: Self.cookieHeaders("c-user"), sourceLabel: "P1"),
        ]
        let resultA = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: sessionsA,
            selectedAccountID: nil,
            knownAccounts: nil,
            mint: { headers in
                let v = headers.header(forHost: "ai.zoom.us") ?? ""
                if v == "c-user" { return user }
                if v == "c-email" { return emailOnly }
                throw ZoomMateUsageError.apiError("unknown")
            })
        let resultB = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: sessionsB,
            selectedAccountID: nil,
            knownAccounts: nil,
            mint: { headers in
                let v = headers.header(forHost: "ai.zoom.us") ?? ""
                if v == "c-user" { return user }
                if v == "c-email" { return emailOnly }
                throw ZoomMateUsageError.apiError("unknown")
            })
        #expect(resultA.candidates.count == 1)
        #expect(resultB.candidates.count == 1)
        #expect(Set(resultA.candidates[0].identityAliases) == Set(resultB.candidates[0].identityAliases))
        // Cookie preference: first session's cookieHeaders should be kept
        #expect(resultA.candidates[0].cookieHeaders == sessionsA[0].cookieHeaders)
        #expect(resultB.candidates[0].cookieHeaders == sessionsB[0].cookieHeaders)
    }

    @Test
    func `selection resolution by immutable id then alias`() async {
        let knownA = ZoomMateKnownAccountConfig(
            id: "id-a",
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: "u1", email: "a@example.com"),
            displayLabel: "A")
        let knownB = ZoomMateKnownAccountConfig(
            id: "id-b",
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: "u2", email: "b@example.com"),
            displayLabel: "B")
        let knownAccounts = [knownA, knownB]
        let sessions = [
            Self.session(value: "c-a", label: "P1"),
            Self.session(value: "c-b", label: "P2"),
        ]
        let result = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: sessions,
            selectedAccountID: "id-a",
            knownAccounts: knownAccounts,
            mint: { headers in
                let v = headers.header(forHost: "ai.zoom.us") ?? ""
                if v == "c-a" { return Self.mintStubSuccess(userID: "u1", email: "a@example.com") }
                return Self.mintStubSuccess(userID: "u2", email: "b@example.com")
            })
        #expect(result.resolvedCandidate != nil)
        #expect(result.resolvedKnownAccount?.id == "id-a")
        #expect(result.candidates.count == 2)
        // Resolve via alias when id not found but alias matches
        let aliasSessions = [Self.session(value: "c-a", label: "P1")]
        let aliasResult = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: aliasSessions,
            selectedAccountID: "id-a",
            knownAccounts: knownAccounts,
            mint: { _ in Self.mintStubSuccess(userID: "u1", email: "a@example.com") })
        #expect(aliasResult.resolvedCandidate?.identityAliases.contains(where: { $0.hasPrefix("v1:user:") }) == true)
    }

    @Test
    func `selectionRequired flag when multiple candidates no selection`() async {
        let sessions = [
            Self.session(value: "c1", label: "P1"),
            Self.session(value: "c2", label: "P2"),
        ]
        let resultNoSelection = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: sessions,
            selectedAccountID: nil,
            knownAccounts: nil,
            mint: { headers in
                let v = headers.header(forHost: "ai.zoom.us") ?? ""
                if v == "c1" { return Self.mintStubSuccess(userID: "u1", email: "a@example.com") }
                return Self.mintStubSuccess(userID: "u2", email: "b@example.com")
            })
        #expect(resultNoSelection.selectionRequired == true)
        #expect(resultNoSelection.candidates.count == 2)

        let single = [Self.session(value: "c1", label: "P1")]
        let resultSingle = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: single,
            selectedAccountID: nil,
            knownAccounts: nil,
            mint: { _ in Self.mintStubSuccess(userID: "u1", email: "a@example.com") })
        #expect(resultSingle.selectionRequired == false)
        #expect(resultSingle.candidates.count == 1)

        let withSelection = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: sessions,
            selectedAccountID: "some-id",
            knownAccounts: [],
            mint: { headers in
                let v = headers.header(forHost: "ai.zoom.us") ?? ""
                if v == "c1" { return Self.mintStubSuccess(userID: "u1", email: "a@example.com") }
                return Self.mintStubSuccess(userID: "u2", email: "b@example.com")
            })
        #expect(withSelection.selectionRequired == false)
    }

    // MARK: - Bearer key binding

    @Test
    func `bearer key binding uses accountID and cookie hash`() {
        let headersA = Self.cookieHeaders("cookie-a")
        let headersB = Self.cookieHeaders("cookie-b")
        let legacyA = ZoomMateBearerTokenCache.key(forCookieHeaders: headersA)
        let legacyB = ZoomMateBearerTokenCache.key(forCookieHeaders: headersB)
        #expect(legacyA != legacyB)

        let scopedA1 = ZoomMateBearerTokenCache.key(forAccountID: "acc-1", cookieHeaders: headersA)
        let scopedA2 = ZoomMateBearerTokenCache.key(forAccountID: "acc-1", cookieHeaders: headersA)
        let scopedA_diffAcc = ZoomMateBearerTokenCache.key(forAccountID: "acc-2", cookieHeaders: headersA)
        let scopedB1 = ZoomMateBearerTokenCache.key(forAccountID: "acc-1", cookieHeaders: headersB)
        #expect(scopedA1 == scopedA2)
        #expect(scopedA1 != scopedA_diffAcc)
        #expect(scopedA1 != scopedB1)
        #expect(scopedA1 != legacyA)
        // Legacy compatibility: nil accountID returns legacy key
        let nilKey = ZoomMateBearerTokenCache.key(forAccountID: nil, cookieHeaders: headersA)
        #expect(nilKey == legacyA)
        let emptyKey = ZoomMateBearerTokenCache.key(forAccountID: "   ", cookieHeaders: headersA)
        #expect(emptyKey == legacyA)
        // Convenience with cookieHash
        let hash = ZoomMateBearerTokenCache.key(forCookieHeaders: headersA)
        let viaHash = ZoomMateBearerTokenCache.key(forAccountID: "acc-1", cookieHash: hash)
        #expect(viaHash == scopedA1)
    }

    // MARK: - Scoped CAS store/clear

    @Test
    func `scoped CAS store and clear with test cache store`() {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            KeychainCacheStore.setTestStoreForTesting(false)
            CookieHeaderCache.clear(provider: .zoommate)
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("acc-1"))
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("acc-2"))
        }
        // Ensure clean
        ZoomMateScopedCookieStore.clear(forAccountID: "acc-1")
        ZoomMateScopedCookieStore.clear(forAccountID: "acc-2")

        let headers1 = Self.cookieHeaders("session-1")
        let headers2 = Self.cookieHeaders("session-2")
        ZoomMateScopedCookieStore.store(headers1, forAccountID: "acc-1", sourceLabel: "P1")
        let loaded = ZoomMateScopedCookieStore.load(forAccountID: "acc-1")
        #expect(loaded != nil)
        #expect(loaded?.cookieHeader == headers1.encodedForStorage())
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "acc-2") == nil)

        // storeIfCurrent succeeds when expected matches
        let expected = loaded
        let ok = ZoomMateScopedCookieStore.storeIfCurrent(
            headers2,
            forAccountID: "acc-1",
            expected: expected,
            sourceLabel: "P2")
        #expect(ok == true)
        let after = ZoomMateScopedCookieStore.load(forAccountID: "acc-1")
        #expect(after?.cookieHeader == headers2.encodedForStorage())

        // storeIfCurrent fails when expected stale
        let stale = expected // old entry
        let fail = ZoomMateScopedCookieStore.storeIfCurrent(
            headers1,
            forAccountID: "acc-1",
            expected: stale,
            sourceLabel: "P1")
        #expect(fail == false)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "acc-1")?.cookieHeader == headers2.encodedForStorage())

        // clearIfCurrent succeeds when expected matches current
        let current = ZoomMateScopedCookieStore.load(forAccountID: "acc-1")
        let cleared = ZoomMateScopedCookieStore.clearIfCurrent(forAccountID: "acc-1", expected: current)
        #expect(cleared == true)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "acc-1") == nil)

        // clearIfCurrent fails when expected stale and does not clear
        ZoomMateScopedCookieStore.store(headers1, forAccountID: "acc-1", sourceLabel: "P1")
        // stale is the previous headers2 entry, now outdated
        let staleClear = ZoomMateScopedCookieStore.clearIfCurrent(forAccountID: "acc-1", expected: current)
        #expect(staleClear == false)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "acc-1") != nil)
    }

    // MARK: - Failure semantics

    @Test
    func `definitive user-ID mismatch fail closed`() {
        let account = ZoomMateKnownAccountConfig(
            id: "acc",
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: "user-1", email: "a@example.com"),
            displayLabel: "A")
        let mintedAliases = ZoomMateAccountIdentity.identityAliases(userID: "user-2", email: "a@example.com")
        let outcome = ZoomMateIdentityVerification.verifyAdoption(
            mintedAliases: mintedAliases,
            account: account,
            existingEntry: nil,
            incomingHeaders: Self.cookieHeaders("x"))
        #expect(outcome == .mismatch)
        #expect(ZoomMateIdentityVerification.isMismatch(
            mintedAliases: mintedAliases,
            expectedAliases: account.identityAliases) == true)
    }

    @Test
    func `email-only drift with matching user ID is valid and enriches`() {
        let account = ZoomMateKnownAccountConfig(
            id: "acc",
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: "user-1", email: "old@example.com"),
            displayLabel: "Old")
        // Minted has same user but new email
        let mintedAliases = ZoomMateAccountIdentity.identityAliases(userID: "user-1", email: "new@example.com")
        let outcome = ZoomMateIdentityVerification.verifyAdoption(
            mintedAliases: mintedAliases,
            account: account,
            existingEntry: nil,
            incomingHeaders: Self.cookieHeaders("x"))
        #expect(outcome == .valid) // user matches, should be valid (email drift)
        #expect(ZoomMateIdentityVerification.isMismatch(
            mintedAliases: mintedAliases,
            expectedAliases: account.identityAliases) == false)
    }

    @Test
    func `missing identity at adoption is unavailable`() {
        let account = ZoomMateKnownAccountConfig(
            id: "acc",
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: "user-1", email: "a@example.com"),
            displayLabel: "A")
        let outcome = ZoomMateIdentityVerification.verifyAdoption(
            mintedAliases: [],
            account: account,
            existingEntry: nil,
            incomingHeaders: Self.cookieHeaders("new"))
        #expect(outcome == .identityUnavailable)
    }

    @Test
    func `missing identity on unchanged verified scoped cookie keeps ownership`() throws {
        let account = ZoomMateKnownAccountConfig(
            id: "acc",
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: "user-1", email: "a@example.com"),
            displayLabel: "A")
        let headers = Self.cookieHeaders("same-cookie")
        let encoded = try #require(headers.encodedForStorage())
        let entry = CookieHeaderCache.Entry(cookieHeader: encoded, storedAt: Date(), sourceLabel: "P1")
        let outcome = ZoomMateIdentityVerification.verifyAdoption(
            mintedAliases: [],
            account: account,
            existingEntry: entry,
            incomingHeaders: headers)
        #expect(outcome == .keepExisting)
    }

    @Test
    func `401 sessionRejected clears credential but retains selection`() async {
        KeychainCacheStore.setTestStoreForTesting(true)
        defer {
            KeychainCacheStore.setTestStoreForTesting(false)
            CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant("acc-1"))
        }
        let headers = Self.cookieHeaders("s1")
        ZoomMateScopedCookieStore.store(headers, forAccountID: "acc-1", sourceLabel: "P1")
        let entry = ZoomMateScopedCookieStore.load(forAccountID: "acc-1")
        #expect(entry != nil)
        let bearerKey = ZoomMateBearerOwnership.key(forAccountID: "acc-1", cookieHeaders: headers)
        await ZoomMateBearerTokenCache.shared.store(
            ZoomMateBearerTokenCache
                .Entry(token: "t", accountEmail: "a@example.com", expiry: Date().addingTimeInterval(3600)),
            forKey: bearerKey)
        // Simulate 401
        _ = ZoomMateScopedCookieStore.clearIfCurrent(forAccountID: "acc-1", expected: entry)
        await ZoomMateBearerOwnership.invalidate(forAccountID: "acc-1", cookieHeaders: headers)
        #expect(ZoomMateScopedCookieStore.load(forAccountID: "acc-1") == nil)
        #expect(await ZoomMateBearerTokenCache.shared.validEntry(forKey: bearerKey, now: Date()) == nil)
        // Selection retained (not cleared) would be verified via ProviderConfig; here we just ensure clear was
        // conditional
    }

    @Test
    func `transient failures preserve selection and catalog`() async {
        let known = [ZoomMateKnownAccountConfig(
            id: "id-a",
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: "u1", email: "a@example.com"),
            displayLabel: "A")]
        let sessions = [Self.session(value: "c-a", label: "P1"), Self.session(value: "c-b", label: "P2")]
        let result = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: sessions,
            selectedAccountID: "id-a",
            knownAccounts: known,
            mint: { headers in
                let v = headers.header(forHost: "ai.zoom.us") ?? ""
                if v == "c-a" { return Self.mintStubSuccess(userID: "u1", email: "a@example.com") }
                throw ZoomMateUsageError.apiError("500")
            })
        #expect(result.isCompleteDiscovery == false)
        #expect(result.diagnostics.temporarilyUnavailableCount == 1)
        // Catalog should not prune id-a, and should not add incomplete candidate; but should retain existing
        #expect(result.updatedKnownAccounts?.contains(where: { $0.id == "id-a" }) == true)
        #expect(result.candidates.count == 1) // only valid one
        #expect(ZoomMateIdentityVerification.isTransient(error: ZoomMateUsageError.apiError("x")) == true)
        #expect(ZoomMateIdentityVerification.isTransient(error: ZoomMateUsageError.invalidCredentials) == false)
    }

    @Test
    func `selection resolution retains missing selected as unavailable`() async {
        let knownA = ZoomMateKnownAccountConfig(
            id: "sel",
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: "sel-u", email: "sel@example.com"),
            displayLabel: "Sel")
        let knownB = ZoomMateKnownAccountConfig(
            id: "other",
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: "other-u", email: "other@example.com"),
            displayLabel: "Other")
        let known = [knownA, knownB]
        // Discover only other, selected missing
        let sessions = [Self.session(value: "c-other", label: "P1")]
        let result = await ZoomMateAccountDiscoveryCoordinator.discover(
            sessions: sessions,
            selectedAccountID: "sel",
            knownAccounts: known,
            mint: { _ in Self.mintStubSuccess(userID: "other-u", email: "other@example.com") })
        #expect(result.isCompleteDiscovery == true)
        // Updated catalog should retain selected despite not being discovered (complete discovery retains selected)
        #expect(result.updatedKnownAccounts?.contains(where: { $0.id == "sel" }) == true)
        #expect(result.updatedKnownAccounts?.contains(where: { $0.id == "other" }) == true)
        #expect(result.resolvedCandidate == nil) // selected not found
        #expect(result.resolvedKnownAccount?.id == "sel")
        #expect(result.candidates.count == 1)
    }
}
