import Foundation
import Testing
@testable import CodexBarCore

struct ZoomMateAccountIdentityTests {
    // MARK: - Helpers

    private static func cookieHeaders(_ value: String = "session=fake") -> ZoomMateCookieHeaders {
        ZoomMateCookieHeaders(headersByHost: ["ai.zoom.us": value, "zoommate.zoom.us": value])
    }

    private static func candidate(
        userID: String?,
        email: String?,
        displayName: String? = nil,
        sourceLabel: String = "Chrome:Default",
        cookieValue: String = "session=fake") -> ZoomMateDiscoveredCandidate
    {
        let aliases = ZoomMateAccountIdentity.identityAliases(userID: userID, email: email)
        let label = ZoomMateAccountIdentity.displayLabel(displayName: displayName, email: email)
        return ZoomMateDiscoveredCandidate(
            identityAliases: aliases,
            displayLabel: label,
            cookieHeaders: Self.cookieHeaders(cookieValue),
            sourceLabel: sourceLabel)
    }

    private static func known(
        id: String,
        userID: String?,
        email: String?,
        label: String) -> ZoomMateKnownAccountConfig
    {
        ZoomMateKnownAccountConfig(
            id: id,
            identityAliases: ZoomMateAccountIdentity.identityAliases(userID: userID, email: email),
            displayLabel: label)
    }

    // MARK: - Normalization reuse

    @Test
    func `email identity key reuses CodexIdentityResolver normalization`() {
        // Trim + lowercase only, no plus/dot stripping
        let keyWithSpaces = ZoomMateAccountIdentity.emailIdentityKey(forEmail: "  FOO@Example.COM  ")
        let keyLower = ZoomMateAccountIdentity.emailIdentityKey(forEmail: "foo@example.com")
        #expect(keyWithSpaces == keyLower)

        // Plus addressing should be distinct (no stripping)
        let plusKey = ZoomMateAccountIdentity.emailIdentityKey(forEmail: "foo+tag@example.com")
        let baseKey = ZoomMateAccountIdentity.emailIdentityKey(forEmail: "foo@example.com")
        #expect(plusKey != baseKey)

        // Dot handling: dots preserved
        let dotted = ZoomMateAccountIdentity.emailIdentityKey(forEmail: "f.o.o@example.com")
        #expect(dotted != baseKey)

        // Direct CodexIdentityResolver check: normalizeEmail trims and lowercases
        #expect(CodexIdentityResolver.normalizeEmail("  FOO@Example.COM  ") == "foo@example.com")
        #expect(CodexIdentityResolver.normalizeEmail("  ") == nil)
        #expect(ZoomMateAccountIdentity.emailIdentityKey(forEmail: "  ") == nil)
    }

    @Test
    func `user identity key trims whitespace and rejects empty`() {
        let key = ZoomMateAccountIdentity.userIdentityKey(forUserID: "  user-123  ")
        let trimmed = ZoomMateAccountIdentity.userIdentityKey(forUserID: "user-123")
        #expect(key == trimmed)
        #expect(ZoomMateAccountIdentity.userIdentityKey(forUserID: "   ") == nil)
        #expect(ZoomMateAccountIdentity.userIdentityKey(forUserID: "") == nil)
    }

    // MARK: - Key stability and domain separation

    @Test
    func `identity keys are stable for same input`() {
        let userKey1 = ZoomMateAccountIdentity.userIdentityKey(forUserID: "user-abc")
        let userKey2 = ZoomMateAccountIdentity.userIdentityKey(forUserID: "user-abc")
        #expect(userKey1 == userKey2)

        let emailKey1 = ZoomMateAccountIdentity.emailIdentityKey(forEmail: "a@b.com")
        let emailKey2 = ZoomMateAccountIdentity.emailIdentityKey(forEmail: "a@b.com")
        #expect(emailKey1 == emailKey2)
    }

    @Test
    func `user and email domains are separated`() {
        // Same raw string should produce different hashes due to domain prefix
        let raw = "same-string@example.com"
        let userKey = ZoomMateAccountIdentity.userIdentityKey(forUserID: raw)
        let emailKey = ZoomMateAccountIdentity.emailIdentityKey(forEmail: raw)
        #expect(userKey != emailKey)
        #expect(userKey?.hasPrefix("v1:user:") == true)
        #expect(emailKey?.hasPrefix("v1:email:") == true)
        // Hex length should be 64 (SHA256)
        #expect(userKey?.dropFirst("v1:user:".count).count == 64)
        #expect(emailKey?.dropFirst("v1:email:".count).count == 64)
    }

    @Test
    func `different inputs produce different keys`() {
        let a = ZoomMateAccountIdentity.userIdentityKey(forUserID: "user-1")
        let b = ZoomMateAccountIdentity.userIdentityKey(forUserID: "user-2")
        #expect(a != b)

        let c = ZoomMateAccountIdentity.emailIdentityKey(forEmail: "a@example.com")
        let d = ZoomMateAccountIdentity.emailIdentityKey(forEmail: "b@example.com")
        #expect(c != d)
    }

    // MARK: - User ID present/absent

    @Test
    func `identity aliases contain user key primary when present`() {
        let withBoth = ZoomMateAccountIdentity.identityAliases(userID: "u123", email: "a@example.com")
        #expect(withBoth.count == 2)
        #expect(withBoth[0].hasPrefix("v1:user:"))
        #expect(withBoth[1].hasPrefix("v1:email:"))

        let userOnly = ZoomMateAccountIdentity.identityAliases(userID: "u123", email: nil)
        #expect(userOnly.count == 1)
        #expect(userOnly[0].hasPrefix("v1:user:"))

        let emailOnly = ZoomMateAccountIdentity.identityAliases(userID: nil, email: "a@example.com")
        #expect(emailOnly.count == 1)
        #expect(emailOnly[0].hasPrefix("v1:email:"))

        let none = ZoomMateAccountIdentity.identityAliases(userID: nil, email: nil)
        #expect(none.isEmpty)
        let emptyUser = ZoomMateAccountIdentity.identityAliases(userID: "   ", email: "   ")
        #expect(emptyUser.isEmpty)
    }

    @Test
    func `discovered candidate marks identity unavailable when no stable identity`() {
        let unavailable = Self.candidate(userID: nil, email: nil)
        #expect(unavailable.isIdentityUnavailable)
        #expect(unavailable.identityAliases.isEmpty)

        let available = Self.candidate(userID: "u1", email: nil)
        #expect(!available.isIdentityUnavailable)
    }

    // MARK: - Deduplication precedence

    @Test
    func `dedupe prefers user-ID key over email alias`() {
        let c1 = Self.candidate(userID: "user-1", email: "shared@example.com", cookieValue: "c1")
        let c2 = Self.candidate(userID: "user-1", email: "shared@example.com", cookieValue: "c2")
        // Same user ID but different cookie values (different Chrome profiles)
        let deduped = ZoomMateAccountDeduplication.deduplicated([c1, c2])
        #expect(deduped.count == 1)
        #expect(deduped[0].cookieHeaders == c1.cookieHeaders) // first wins
    }

    @Test
    func `dedupe merges email-only with single user sharing same email`() {
        let user = Self.candidate(userID: "user-1", email: "shared@example.com", cookieValue: "user")
        let emailOnly = Self.candidate(userID: nil, email: "shared@example.com", cookieValue: "email")
        let deduped = ZoomMateAccountDeduplication.deduplicated([user, emailOnly])
        #expect(deduped.count == 1)
        // User candidate is first, so it remains
        #expect(deduped[0].identityAliases.contains(where: { $0.hasPrefix("v1:user:") }))
        #expect(deduped[0].cookieHeaders == user.cookieHeaders)

        let reverse = ZoomMateAccountDeduplication.deduplicated([emailOnly, user])
        #expect(reverse.count == 1)
        // Email-only first is upgraded in place with the user key (order-independent alias set, importer-order cookie
        // preference)
        #expect(reverse[0].cookieHeaders == emailOnly.cookieHeaders)
        #expect(reverse[0].sourceLabel == emailOnly.sourceLabel)
        #expect(reverse[0].identityAliases.contains(where: { $0.hasPrefix("v1:user:") }))
        #expect(Set(reverse[0].identityAliases) == Set(user.identityAliases))
        // Alias sets must be identical regardless of ordering
        #expect(Set(deduped[0].identityAliases) == Set(reverse[0].identityAliases))
    }

    @Test
    func `dedupe does not merge distinct user IDs with same email when ambiguous`() {
        let a = Self.candidate(userID: "user-1", email: "shared@example.com", cookieValue: "a")
        let b = Self.candidate(userID: "user-2", email: "shared@example.com", cookieValue: "b")
        let deduped = ZoomMateAccountDeduplication.deduplicated([a, b])
        #expect(deduped.count == 2)

        // Email-only with ambiguous email should not merge with either user
        let emailOnly = Self.candidate(userID: nil, email: "shared@example.com", cookieValue: "e")
        let withEmailOnly = ZoomMateAccountDeduplication.deduplicated([a, b, emailOnly])
        #expect(withEmailOnly.count == 3)

        let ambiguous = ZoomMateAccountDeduplication.ambiguousEmailKeys(in: [a, b, emailOnly])
        #expect(!ambiguous.isEmpty)
        #expect(ambiguous.contains(where: { $0.hasPrefix("v1:email:") }))
    }

    @Test
    func `ambiguous email never merges or auto-selects`() {
        // Two users share same email -> ambiguous -> dedup keeps both
        let u1 = Self.candidate(userID: "uid-1", email: "dup@example.com")
        let u2 = Self.candidate(userID: "uid-2", email: "dup@example.com")
        let deduped = ZoomMateAccountDeduplication.deduplicated([u1, u2])
        #expect(deduped.count == 2)

        // Verify ambiguous detection
        let ambiguous = ZoomMateAccountDeduplication.ambiguousEmailKeys(in: [u1, u2])
        #expect(ambiguous.count == 1)

        // Distinct emails not ambiguous
        let v1 = Self.candidate(userID: "uid-1", email: "a@example.com")
        let v2 = Self.candidate(userID: "uid-2", email: "b@example.com")
        let notAmbiguous = ZoomMateAccountDeduplication.ambiguousEmailKeys(in: [v1, v2])
        #expect(notAmbiguous.isEmpty)
    }

    @Test
    func `dedupe excludes unavailable candidates`() {
        let unavailable = Self.candidate(userID: nil, email: nil)
        let valid = Self.candidate(userID: "u1", email: "a@b.com")
        let result = ZoomMateAccountDeduplication.deduplicated([unavailable, valid])
        #expect(result.count == 1)
        #expect(result[0] == valid)
    }

    // MARK: - Mint decoding

    @Test
    func `mint decodes user_id and display_name alongside email and tolerates missing fields`() async throws {
        let stubWithAll = ProviderHTTPTransportStub { request in
            let body = """
            {"success": true, "data": {"nak": "jwt-all", "user_profile": {
                "user_id": "uid-123", "email": "user@example.com",
                "display_name": "Test User"}}}
            """
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
        let mintedAll = try await ZoomMateUsageFetcher.mintBearerToken(
            cookieHeaders: Self.cookieHeaders("s=1"),
            transport: stubWithAll)
        #expect(mintedAll.bearerToken == "jwt-all")
        #expect(mintedAll.accountEmail == "user@example.com")
        #expect(mintedAll.accountUserID == "uid-123")
        #expect(mintedAll.accountDisplayName == "Test User")

        let stubMissingProfile = ProviderHTTPTransportStub { request in
            let body = "{\"success\": true, \"data\": {\"nak\": \"jwt-noprofile\"}}"
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
        let mintedMissing = try await ZoomMateUsageFetcher.mintBearerToken(
            cookieHeaders: Self.cookieHeaders("s=1"),
            transport: stubMissingProfile)
        #expect(mintedMissing.accountEmail == nil)
        #expect(mintedMissing.accountUserID == nil)
        #expect(mintedMissing.accountDisplayName == nil)

        let stubPartial = ProviderHTTPTransportStub { request in
            let body = """
            {"success": true, "data": {"nak": "jwt-partial", "user_profile": {"display_name": "Only Name"}}}
            """
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
        let mintedPartial = try await ZoomMateUsageFetcher.mintBearerToken(
            cookieHeaders: Self.cookieHeaders("s=1"),
            transport: stubPartial)
        #expect(mintedPartial.accountEmail == nil)
        #expect(mintedPartial.accountUserID == nil)
        #expect(mintedPartial.accountDisplayName == "Only Name")

        let stubEmptyStrings = ProviderHTTPTransportStub { request in
            let body = """
            {"success": true, "data": {"nak": "jwt-empty", "user_profile": {
                "user_id": "   ", "email": "  ", "display_name": ""}}}
            """
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
        let mintedEmpty = try await ZoomMateUsageFetcher.mintBearerToken(
            cookieHeaders: Self.cookieHeaders("s=1"),
            transport: stubEmptyStrings)
        #expect(mintedEmpty.accountEmail == nil)
        #expect(mintedEmpty.accountUserID == nil)
        #expect(mintedEmpty.accountDisplayName == nil)
    }

    // MARK: - Catalog replace/merge/retain-selected

    @Test
    func `complete discovery prunes missing unselected but retains selected`() throws {
        let existing = [
            Self.known(id: "id-a", userID: "user-a", email: nil, label: "A"),
            Self.known(id: "id-b", userID: "user-b", email: nil, label: "B"),
            Self.known(id: "selected", userID: "user-selected", email: nil, label: "Selected"),
        ]
        // Complete discovery finds only A
        let discovered = [
            Self.candidate(userID: "user-a", email: nil, displayName: "A"),
        ]
        let updated = ZoomMateAccountCatalog.updatedKnownAccounts(
            existing: existing,
            selectedAccountID: "selected",
            discovered: discovered,
            isCompleteDiscovery: true)
        #expect(updated != nil)
        let ids = try #require(updated?.map(\.id))
        #expect(ids.contains("id-a"))
        #expect(ids.contains("selected")) // retained as unavailable
        #expect(!ids.contains("id-b")) // pruned
        #expect(ids.count == 2)
    }

    @Test
    func `complete discovery with no selection prunes all missing unselected`() {
        let existing = [
            Self.known(id: "id-a", userID: "user-a", email: nil, label: "A"),
            Self.known(id: "id-b", userID: "user-b", email: nil, label: "B"),
        ]
        let discovered: [ZoomMateDiscoveredCandidate] = []
        let updated = ZoomMateAccountCatalog.updatedKnownAccounts(
            existing: existing,
            selectedAccountID: nil,
            discovered: discovered,
            isCompleteDiscovery: true)
        #expect(updated == nil || updated!.isEmpty)
    }

    @Test
    func `partial discovery only merges and never prunes`() throws {
        let existing = [
            Self.known(id: "id-a", userID: "user-a", email: nil, label: "A"),
            Self.known(id: "id-b", userID: "user-b", email: nil, label: "B"),
        ]
        let discovered = [
            Self.candidate(userID: "user-a", email: nil, displayName: "A updated"),
            Self.candidate(userID: "user-c", email: nil, displayName: "C"),
        ]
        let updatedPartial = ZoomMateAccountCatalog.updatedKnownAccounts(
            existing: existing,
            selectedAccountID: "id-a",
            discovered: discovered,
            isCompleteDiscovery: false)
        #expect(updatedPartial != nil)
        // Should retain id-b even though not discovered, plus add new id-c
        #expect(try #require(updatedPartial?.contains(where: { $0.id == "id-b" })))
        #expect(try #require(updatedPartial?.contains(where: { $0.id == "id-a" })))
        #expect(updatedPartial?.count == 3)
        // Label enrichment happened for matched entry
        let enriched = try #require(updatedPartial?.first(where: { $0.id == "id-a" }))
        #expect(enriched.displayLabel == "A updated")
    }

    @Test
    func `partial discovery with empty discovered retains all`() {
        let existing = [
            Self.known(id: "id-a", userID: "user-a", email: nil, label: "A"),
        ]
        let updated = ZoomMateAccountCatalog.updatedKnownAccounts(
            existing: existing,
            selectedAccountID: "id-a",
            discovered: [],
            isCompleteDiscovery: false)
        #expect(updated?.count == 1)
        #expect(updated?.first?.id == "id-a")
    }

    @Test
    func `catalog enriches email record with user ID without changing id`() throws {
        let existing = [
            ZoomMateKnownAccountConfig(
                id: "stable-id",
                identityAliases: ZoomMateAccountIdentity.identityAliases(userID: nil, email: "user@example.com"),
                displayLabel: "user@example.com"),
        ]
        let discovered = [
            Self.candidate(userID: "uid-123", email: "user@example.com", displayName: "User"),
        ]
        let updated = ZoomMateAccountCatalog.updatedKnownAccounts(
            existing: existing,
            selectedAccountID: "stable-id",
            discovered: discovered,
            isCompleteDiscovery: true)
        #expect(updated?.count == 1)
        let entry = try #require(updated?.first)
        #expect(entry.id == "stable-id") // id unchanged
        #expect(entry.identityAliases.count == 2)
        #expect(entry.identityAliases.contains(where: { $0.hasPrefix("v1:user:") }))
        #expect(entry.identityAliases.contains(where: { $0.hasPrefix("v1:email:") }))
    }

    @Test
    func `catalog ignores unavailable candidates`() {
        let existing: [ZoomMateKnownAccountConfig]? = nil
        let unavailable = Self.candidate(userID: nil, email: nil)
        let updated = ZoomMateAccountCatalog.updatedKnownAccounts(
            existing: existing,
            selectedAccountID: nil,
            discovered: [unavailable],
            isCompleteDiscovery: true)
        #expect(updated == nil)
    }

    @Test
    func `provider reset clears catalog and selection`() {
        var config = ProviderConfig(id: .zoommate)
        config.zoomMateSelectedAccountID = "selected-id"
        config.zoomMateKnownAccounts = [
            ZoomMateKnownAccountConfig(id: "a", identityAliases: ["v1:user:abc"], displayLabel: "A"),
        ]
        config.clearZoomMateAccountState()
        #expect(config.zoomMateSelectedAccountID == nil)
        #expect(config.zoomMateKnownAccounts == nil)
    }

    // MARK: - Config round-trip with absent fields

    @Test
    func `config round-trips with absent zoomMate fields`() throws {
        let config = CodexBarConfig(providers: [ProviderConfig(id: .zoommate)])
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(CodexBarConfig.self, from: data)
        let provider = try #require(decoded.providerConfig(for: .zoommate))
        #expect(provider.zoomMateSelectedAccountID == nil)
        #expect(provider.zoomMateKnownAccounts == nil)

        // JSON without zoomMate keys should not contain them
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("zoomMateSelectedAccountID"))
        #expect(!json.contains("zoomMateKnownAccounts"))

        // Older JSON missing fields decodes cleanly
        let oldJSON = Data("""
        {"version":1,"providers":[{"id":"zoommate"}]}
        """.utf8)
        let oldConfig = try JSONDecoder().decode(CodexBarConfig.self, from: oldJSON)
        let oldProvider = try #require(oldConfig.providerConfig(for: .zoommate))
        #expect(oldProvider.zoomMateSelectedAccountID == nil)
        #expect(oldProvider.zoomMateKnownAccounts == nil)
    }

    @Test
    func `config persists and restores zoomMate fields`() throws {
        var config = CodexBarConfig(providers: [ProviderConfig(id: .zoommate)])
        var provider = try #require(config.providerConfig(for: .zoommate))
        provider.zoomMateSelectedAccountID = "sel-123"
        let known = ZoomMateKnownAccountConfig(
            id: "acc-1",
            identityAliases: ["v1:user:abc", "v1:email:def"],
            displayLabel: "Test — test@example.com")
        provider.zoomMateKnownAccounts = [known]
        config.setProviderConfig(provider)

        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(CodexBarConfig.self, from: data)
        let restored = try #require(decoded.providerConfig(for: .zoommate))
        #expect(restored.zoomMateSelectedAccountID == "sel-123")
        #expect(restored.zoomMateKnownAccounts == [known])

        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("zoomMateSelectedAccountID"))
        #expect(json.contains("zoomMateKnownAccounts"))
    }

    @Test
    func `config round-trip preserves nil vs empty distinction`() throws {
        var config = CodexBarConfig(providers: [ProviderConfig(id: .zoommate)])
        var provider = try #require(config.providerConfig(for: .zoommate))
        provider.zoomMateKnownAccounts = []
        config.setProviderConfig(provider)
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(CodexBarConfig.self, from: data)
        // Empty array round-trips as empty array (not nil) when explicitly set to []
        let restored = try #require(decoded.providerConfig(for: .zoommate))
        #expect(restored.zoomMateKnownAccounts == [])
    }

    // MARK: - Diagnostic redaction

    @Test
    func `sanitizedForDump redacts zoomMate selection and known accounts`() throws {
        var provider = ProviderConfig(id: .zoommate)
        provider.zoomMateSelectedAccountID = "secret-selected-id"
        provider.zoomMateKnownAccounts = [
            ZoomMateKnownAccountConfig(
                id: "secret-id",
                identityAliases: ["v1:user:secret-hash", "v1:email:another-secret"],
                displayLabel: "Sensitive — user@example.com"),
        ]
        let config = CodexBarConfig(providers: [provider])
        let redacted = config.sanitizedForDump(showSecrets: false)
        let rp = try #require(redacted.providerConfig(for: .zoommate))
        #expect(rp.zoomMateSelectedAccountID == "[REDACTED]")
        let redactedKnown = try #require(rp.zoomMateKnownAccounts)
        #expect(redactedKnown.count == 1)
        #expect(redactedKnown[0].id == "[REDACTED]")
        #expect(redactedKnown[0].identityAliases == ["[REDACTED]", "[REDACTED]"])
        #expect(redactedKnown[0].displayLabel == "[REDACTED]")

        // Ensure original not mutated and showSecrets preserves
        let unredacted = config.sanitizedForDump(showSecrets: true)
        let up = try #require(unredacted.providerConfig(for: .zoommate))
        #expect(up.zoomMateSelectedAccountID == "secret-selected-id")

        // JSON output should not contain raw secrets when redacted
        let redactedData = try JSONEncoder().encode(redacted)
        let redactedJSON = try #require(String(data: redactedData, encoding: .utf8))
        #expect(!redactedJSON.contains("secret-selected-id"))
        #expect(!redactedJSON.contains("secret-id"))
        #expect(!redactedJSON.contains("secret-hash"))
        #expect(redactedJSON.contains("[REDACTED]"))
    }

    @Test
    func `config dump redaction is marker-style`() throws {
        var provider = ProviderConfig(id: .zoommate)
        provider.zoomMateSelectedAccountID = "marker-selected"
        provider.zoomMateKnownAccounts = [
            ZoomMateKnownAccountConfig(id: "m1", identityAliases: ["v1:user:marker1"], displayLabel: "Marker Label"),
        ]
        var other = ProviderConfig(id: .openai)
        other.apiKey = "openai-secret"
        let config = CodexBarConfig(providers: [provider, other])
        let redacted = config.sanitizedForDump(showSecrets: false)
        let data = try JSONEncoder().encode(redacted)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("marker-selected"))
        #expect(!json.contains("marker1"))
        #expect(!json.contains("Marker Label"))
        #expect(json.contains("[REDACTED]"))
    }
}
