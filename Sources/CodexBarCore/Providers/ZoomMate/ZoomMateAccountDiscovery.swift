import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// MARK: - Discovery session abstraction (platform independent)

public struct ZoomMateDiscoverySession: Sendable, Equatable {
    public let cookieHeaders: ZoomMateCookieHeaders
    public let sourceLabel: String
    public init(cookieHeaders: ZoomMateCookieHeaders, sourceLabel: String) {
        self.cookieHeaders = cookieHeaders
        self.sourceLabel = sourceLabel
    }

    #if os(macOS)
    init(_ info: ZoomMateCookieImporter.SessionInfo) {
        self.cookieHeaders = info.cookieHeaders
        self.sourceLabel = info.sourceLabel
    }
    #endif
}

// MARK: - Classification

public enum ZoomMateDiscoveryClassification: Sendable, Equatable {
    case valid
    case invalidCredentials
    case temporarilyUnavailable
    case identityUnavailable
}

// MARK: - Discovery result types

public struct ZoomMateDiscoveryResult: Sendable {
    public let candidates: [ZoomMateDiscoveredCandidate]
    public let updatedKnownAccounts: [ZoomMateKnownAccountConfig]?
    public let resolvedCandidate: ZoomMateDiscoveredCandidate?
    public let resolvedKnownAccount: ZoomMateKnownAccountConfig?
    public let selectionRequired: Bool
    public let isCompleteDiscovery: Bool
    public let diagnostics: Diagnostics
    public let allClassifications: [ClassifiedSession]
    public struct Diagnostics: Sendable, Equatable {
        public let validCount: Int
        public let invalidCredentialsCount: Int
        public let temporarilyUnavailableCount: Int
        public let identityUnavailableCount: Int
        public let totalSessions: Int
        public let distinctHashesMinted: Int
        public init(
            validCount: Int,
            invalidCredentialsCount: Int,
            temporarilyUnavailableCount: Int,
            identityUnavailableCount: Int,
            totalSessions: Int,
            distinctHashesMinted: Int)
        {
            self.validCount = validCount
            self.invalidCredentialsCount = invalidCredentialsCount
            self.temporarilyUnavailableCount = temporarilyUnavailableCount
            self.identityUnavailableCount = identityUnavailableCount
            self.totalSessions = totalSessions
            self.distinctHashesMinted = distinctHashesMinted
        }
    }

    public struct ClassifiedSession: Sendable {
        public let session: ZoomMateDiscoverySession
        public let classification: ZoomMateDiscoveryClassification
        public let candidate: ZoomMateDiscoveredCandidate?
        public let minted: ZoomMateUsageFetcher.MintedToken?
        public let cookieHash: String
        public init(
            session: ZoomMateDiscoverySession,
            classification: ZoomMateDiscoveryClassification,
            candidate: ZoomMateDiscoveredCandidate?,
            minted: ZoomMateUsageFetcher.MintedToken?,
            cookieHash: String)
        {
            self.session = session
            self.classification = classification
            self.candidate = candidate
            self.minted = minted
            self.cookieHash = cookieHash
        }
    }
}

// MARK: - Discovery coordinator

public enum ZoomMateAccountDiscoveryCoordinator {
    private static let maxConcurrentMints = 3
    public static func discover(
        sessions: [ZoomMateDiscoverySession],
        selectedAccountID: String?,
        knownAccounts: [ZoomMateKnownAccountConfig]?,
        mint: @Sendable @escaping (ZoomMateCookieHeaders) async throws -> ZoomMateUsageFetcher
            .MintedToken) async -> ZoomMateDiscoveryResult
    {
        if sessions.isEmpty {
            let updated = ZoomMateAccountCatalog.updatedKnownAccounts(
                existing: knownAccounts,
                selectedAccountID: selectedAccountID,
                discovered: [],
                isCompleteDiscovery: true)
            return ZoomMateDiscoveryResult(
                candidates: [],
                updatedKnownAccounts: updated,
                resolvedCandidate: nil,
                resolvedKnownAccount: nil,
                selectionRequired: false,
                isCompleteDiscovery: true,
                diagnostics: ZoomMateDiscoveryResult.Diagnostics(
                    validCount: 0,
                    invalidCredentialsCount: 0,
                    temporarilyUnavailableCount: 0,
                    identityUnavailableCount: 0,
                    totalSessions: 0,
                    distinctHashesMinted: 0),
                allClassifications: [])
        }
        var seenHashes = Set<String>()
        var orderedHashes: [String] = []
        var hashToSession: [String: ZoomMateDiscoverySession] = [:]
        for session in sessions {
            let hash = ZoomMateBearerTokenCache.key(forCookieHeaders: session.cookieHeaders)
            if !seenHashes.contains(hash) {
                seenHashes.insert(hash)
                orderedHashes.append(hash)
                hashToSession[hash] = session
            }
        }
        var classified: [ZoomMateDiscoveryResult.ClassifiedSession] = []
        classified.reserveCapacity(orderedHashes.count)
        let chunks = orderedHashes.chunked(into: Self.maxConcurrentMints)
        for chunk in chunks {
            await withTaskGroup(of: ZoomMateDiscoveryResult.ClassifiedSession.self) { group in
                for hash in chunk {
                    let session = hashToSession[hash]!
                    group.addTask {
                        await Self.classify(session: session, hash: hash, mint: mint)
                    }
                }
                for await result in group {
                    classified.append(result)
                }
            }
        }
        let orderMap: [String: Int] = Dictionary(uniqueKeysWithValues: orderedHashes.enumerated().map { ($1, $0) })
        classified.sort { (orderMap[$0.cookieHash] ?? 0) < (orderMap[$1.cookieHash] ?? 0) }
        let validCandidates = classified.compactMap(\.candidate)
        let dedupedCandidates = ZoomMateAccountDeduplication.deduplicated(validCandidates)
        let validCount = classified.count(where: { $0.classification == .valid })
        let invalidCount = classified.count(where: { $0.classification == .invalidCredentials })
        let tempCount = classified.count(where: { $0.classification == .temporarilyUnavailable })
        let identityUnavailableCount = classified.count(where: { $0.classification == .identityUnavailable })
        let resolution = ZoomMateAccountResolver.resolve(
            candidates: dedupedCandidates,
            existing: knownAccounts,
            selectedAccountID: selectedAccountID,
            isCompleteDiscovery: tempCount == 0,
            unresolvedIdentityCount: identityUnavailableCount)
        let resolvedCandidates = resolution.resolvedAccounts.map(\.candidate)
        let resolvedSelection = resolution.selectedAccount
        let selectedKnown = resolution.updatedKnownAccounts.first { $0.id == selectedAccountID }
        let selectionRequired = selectedAccountID == nil && resolution.updatedKnownAccounts.count > 1
        let isComplete = resolution.isCompleteDiscovery
        return ZoomMateDiscoveryResult(
            candidates: resolvedCandidates,
            updatedKnownAccounts: resolution.updatedKnownAccounts,
            resolvedCandidate: resolvedSelection?.candidate,
            resolvedKnownAccount: resolvedSelection?.account ?? selectedKnown,
            selectionRequired: selectionRequired,
            isCompleteDiscovery: isComplete,
            diagnostics: ZoomMateDiscoveryResult.Diagnostics(
                validCount: validCount,
                invalidCredentialsCount: invalidCount,
                temporarilyUnavailableCount: tempCount,
                identityUnavailableCount: identityUnavailableCount,
                totalSessions: sessions.count,
                distinctHashesMinted: orderedHashes.count),
            allClassifications: classified)
    }

    public static func discover(
        sessions: [ZoomMateDiscoverySession],
        selectedAccountID: String?,
        knownAccounts: [ZoomMateKnownAccountConfig]?,
        transport: any ProviderHTTPTransport,
        timeout: TimeInterval = 15) async -> ZoomMateDiscoveryResult
    {
        await self.discover(
            sessions: sessions,
            selectedAccountID: selectedAccountID,
            knownAccounts: knownAccounts,
            mint: { headers in
                try await ZoomMateUsageFetcher.mintBearerToken(
                    cookieHeaders: headers,
                    timeout: timeout,
                    transport: transport)
            })
    }

    #if os(macOS)
    public static func discover(
        importerSessions: [ZoomMateCookieImporter.SessionInfo],
        selectedAccountID: String?,
        knownAccounts: [ZoomMateKnownAccountConfig]?,
        transport: any ProviderHTTPTransport,
        timeout: TimeInterval = 15) async -> ZoomMateDiscoveryResult
    {
        let sessions = importerSessions.map { ZoomMateDiscoverySession($0) }
        return await Self.discover(
            sessions: sessions,
            selectedAccountID: selectedAccountID,
            knownAccounts: knownAccounts,
            transport: transport,
            timeout: timeout)
    }

    public static func discover(
        importerSessions: [ZoomMateCookieImporter.SessionInfo],
        selectedAccountID: String?,
        knownAccounts: [ZoomMateKnownAccountConfig]?,
        mint: @Sendable @escaping (ZoomMateCookieHeaders) async throws -> ZoomMateUsageFetcher
            .MintedToken) async -> ZoomMateDiscoveryResult
    {
        let sessions = importerSessions.map { ZoomMateDiscoverySession($0) }
        return await Self.discover(
            sessions: sessions,
            selectedAccountID: selectedAccountID,
            knownAccounts: knownAccounts,
            mint: mint)
    }
    #endif
    private static func classify(
        session: ZoomMateDiscoverySession,
        hash: String,
        mint: @Sendable @escaping (ZoomMateCookieHeaders) async throws -> ZoomMateUsageFetcher
            .MintedToken) async -> ZoomMateDiscoveryResult.ClassifiedSession
    {
        do {
            let minted = try await mint(session.cookieHeaders)
            let aliases = ZoomMateAccountIdentity.identityAliases(
                userID: minted.accountUserID,
                email: minted.accountEmail)
            if aliases.isEmpty {
                return ZoomMateDiscoveryResult.ClassifiedSession(
                    session: session,
                    classification: .identityUnavailable,
                    candidate: nil,
                    minted: minted,
                    cookieHash: hash)
            }
            let label = ZoomMateAccountIdentity.displayLabel(
                displayName: minted.accountDisplayName,
                email: minted.accountEmail)
            let candidate = ZoomMateDiscoveredCandidate(
                identityAliases: aliases,
                displayLabel: label,
                cookieHeaders: session.cookieHeaders,
                sourceLabel: session.sourceLabel)
            return ZoomMateDiscoveryResult.ClassifiedSession(
                session: session,
                classification: .valid,
                candidate: candidate,
                minted: minted,
                cookieHash: hash)
        } catch let error as ZoomMateUsageError {
            switch error {
            case .invalidCredentials:
                return ZoomMateDiscoveryResult.ClassifiedSession(
                    session: session,
                    classification: .invalidCredentials,
                    candidate: nil,
                    minted: nil,
                    cookieHash: hash)
            case .apiError, .parseFailed, .noCapture, .noSession, .accountSelectionRequired:
                return ZoomMateDiscoveryResult.ClassifiedSession(
                    session: session,
                    classification: .temporarilyUnavailable,
                    candidate: nil,
                    minted: nil,
                    cookieHash: hash)
            }
        } catch is CancellationError {
            return ZoomMateDiscoveryResult.ClassifiedSession(
                session: session,
                classification: .temporarilyUnavailable,
                candidate: nil,
                minted: nil,
                cookieHash: hash)
        } catch {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                return ZoomMateDiscoveryResult.ClassifiedSession(
                    session: session,
                    classification: .temporarilyUnavailable,
                    candidate: nil,
                    minted: nil,
                    cookieHash: hash)
            }
            return ZoomMateDiscoveryResult.ClassifiedSession(
                session: session,
                classification: .temporarilyUnavailable,
                candidate: nil,
                minted: nil,
                cookieHash: hash)
        }
    }

    private static func resolveSelection(
        selectedAccountID: String?,
        knownAccounts: [ZoomMateKnownAccountConfig]?,
        candidates: [ZoomMateDiscoveredCandidate]) -> (ZoomMateDiscoveredCandidate?, ZoomMateKnownAccountConfig?)
    {
        guard let selectedAccountID, let knownAccounts else { return (nil, nil) }
        guard let selectedKnown = knownAccounts.first(where: { $0.id == selectedAccountID }) else {
            return (nil, nil)
        }
        let ambiguous = ZoomMateAccountDeduplication.ambiguousEmailKeys(in: candidates)
        let selectedEffective = Set(selectedKnown.identityAliases.filter { !ambiguous.contains($0) })
        if !selectedEffective.isEmpty {
            for candidate in candidates {
                let candEffective = ZoomMateAccountDeduplication.effectiveAliases(for: candidate, ambiguous: ambiguous)
                if !candEffective.isDisjoint(with: selectedEffective) {
                    return (candidate, selectedKnown)
                }
            }
        } else {
            for candidate in candidates where Set(candidate.identityAliases) == Set(selectedKnown.identityAliases) {
                return (candidate, selectedKnown)
            }
        }
        return (nil, selectedKnown)
    }
}

extension Array {
    fileprivate func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        var chunks: [[Element]] = []
        var index = 0
        while index < self.count {
            let end = Swift.min(index + size, self.count)
            chunks.append(Array(self[index..<end]))
            index = end
        }
        return chunks
    }
}

// MARK: - Scoped cookie + bearer ownership primitives

public enum ZoomMateScopedCookieStore {
    public static func store(
        _ headers: ZoomMateCookieHeaders,
        forAccountID accountID: String,
        sourceLabel: String,
        now: Date = Date())
    {
        guard let encoded = headers.encodedForStorage(), !encoded.isEmpty else { return }
        CookieHeaderCache.store(
            provider: .zoommate,
            scope: .providerVariant(accountID),
            cookieHeader: encoded,
            sourceLabel: sourceLabel,
            now: now)
    }

    public static func load(forAccountID accountID: String) -> CookieHeaderCache.Entry? {
        CookieHeaderCache.load(provider: .zoommate, scope: .providerVariant(accountID))
    }

    public static func loadHeaders(forAccountID accountID: String) -> ZoomMateCookieHeaders? {
        guard let entry = load(forAccountID: accountID),
              let headers = ZoomMateCookieHeaders.decodeFromStorage(entry.cookieHeader) else { return nil }
        return headers
    }

    public static func clearIfCurrent(forAccountID accountID: String, expected: CookieHeaderCache.Entry?) -> Bool {
        CookieHeaderCache.clearIfCurrent(provider: .zoommate, scope: .providerVariant(accountID), expected: expected)
    }

    public static func storeIfCurrent(
        _ headers: ZoomMateCookieHeaders,
        forAccountID accountID: String,
        expected: CookieHeaderCache.Entry?,
        sourceLabel: String,
        now: Date = Date()) -> Bool
    {
        guard let encoded = headers.encodedForStorage(), !encoded.isEmpty else { return false }
        return CookieHeaderCache.storeIfCurrent(
            provider: .zoommate,
            scope: .providerVariant(accountID),
            expected: expected,
            cookieHeader: encoded,
            sourceLabel: sourceLabel,
            now: now)
    }

    public static func clear(forAccountID accountID: String) {
        _ = CookieHeaderCache.clear(provider: .zoommate, scope: .providerVariant(accountID))
    }
}

public enum ZoomMateBearerOwnership {
    public static func key(forAccountID accountID: String?, cookieHeaders: ZoomMateCookieHeaders) -> String {
        ZoomMateBearerTokenCache.key(forAccountID: accountID, cookieHeaders: cookieHeaders)
    }

    public static func key(forAccountID accountID: String, cookieHash: String) -> String {
        ZoomMateBearerTokenCache.key(forAccountID: accountID, cookieHash: cookieHash)
    }

    public static func invalidate(forAccountID accountID: String?, cookieHeaders: ZoomMateCookieHeaders) async {
        let key = Self.key(forAccountID: accountID, cookieHeaders: cookieHeaders)
        await ZoomMateBearerTokenCache.shared.invalidate(forKey: key)
    }

    public static func invalidate(forAccountID accountID: String, cookieHash: String) async {
        let key = Self.key(forAccountID: accountID, cookieHash: cookieHash)
        await ZoomMateBearerTokenCache.shared.invalidate(forKey: key)
    }
}

// MARK: - Identity verification and failure semantics

public enum ZoomMateIdentityVerification {
    public enum AdoptionOutcome: Sendable, Equatable {
        case valid
        case mismatch
        case identityUnavailable
        case keepExisting
    }

    public enum SessionOutcome: Sendable, Equatable {
        case sessionRejected
        case transient
        case mismatch
        case keep
    }

    public static func verifyAdoption(
        mintedAliases: [String],
        account: ZoomMateKnownAccountConfig,
        existingEntry: CookieHeaderCache.Entry?,
        incomingHeaders: ZoomMateCookieHeaders) -> AdoptionOutcome
    {
        if mintedAliases.isEmpty {
            if let existingEntry,
               let existingHeaders = ZoomMateCookieHeaders.decodeFromStorage(existingEntry.cookieHeader),
               let incomingEncoded = incomingHeaders.encodedForStorage(),
               let existingEncoded = existingHeaders.encodedForStorage(), incomingEncoded == existingEncoded
            {
                return .keepExisting
            }
            return .identityUnavailable
        }
        let mintedUser = mintedAliases.first(where: { $0.hasPrefix("v1:user:") })
        let accountUser = account.identityAliases.first(where: { $0.hasPrefix("v1:user:") })
        if let mintedUser, let accountUser, mintedUser != accountUser {
            return .mismatch
        }
        let overlap = !Set(mintedAliases).isDisjoint(with: account.identityAliases)
        if overlap {
            return .valid
        }
        return .mismatch
    }

    public static func isMismatch(mintedAliases: [String], expectedAliases: [String]) -> Bool {
        if mintedAliases.isEmpty { return false }
        let mintedUser = mintedAliases.first(where: { $0.hasPrefix("v1:user:") })
        let expectedUser = expectedAliases.first(where: { $0.hasPrefix("v1:user:") })
        if let mintedUser, let expectedUser, mintedUser != expectedUser {
            return true
        }
        return false
    }

    public static func sessionRejectedOutcome(for error: ZoomMateUsageError) -> SessionOutcome {
        switch error {
        case .invalidCredentials: .sessionRejected
        case .apiError, .parseFailed, .noCapture, .noSession, .accountSelectionRequired: .transient
        }
    }

    public static func isTransient(error: any Error) -> Bool {
        if let zoomError = error as? ZoomMateUsageError {
            switch zoomError {
            case .invalidCredentials: return false
            case .apiError, .parseFailed, .noCapture, .noSession, .accountSelectionRequired: return true
            }
        }
        return true
    }
}

public enum ZoomMateScopedAdoption {
    public enum PrepareOutcome: Sendable, Equatable {
        case prepared(entry: CookieHeaderCache.Entry)
        case verificationFailed(ZoomMateIdentityVerification.AdoptionOutcome)
        case storeFailed
    }

    public enum SwitchOutcome: Sendable, Equatable {
        case succeeded
        case verificationFailed(ZoomMateIdentityVerification.AdoptionOutcome)
        case storeFailed
        case persistFailed
    }

    /// Phase 1: verify and store new scoped entry if current.
    public static func prepare(
        candidate: ZoomMateDiscoveredCandidate,
        account: ZoomMateKnownAccountConfig,
        expectedNewEntry: CookieHeaderCache.Entry?) -> PrepareOutcome
    {
        let verification = ZoomMateIdentityVerification.verifyAdoption(
            mintedAliases: candidate.identityAliases,
            account: account,
            existingEntry: expectedNewEntry,
            incomingHeaders: candidate.cookieHeaders)
        switch verification {
        case .mismatch:
            return .verificationFailed(.mismatch)
        case .identityUnavailable:
            return .verificationFailed(.identityUnavailable)
        case .keepExisting:
            if let existing = expectedNewEntry {
                return .prepared(entry: existing)
            }
            return .verificationFailed(.keepExisting)
        case .valid:
            break
        }
        let ok = ZoomMateScopedCookieStore.storeIfCurrent(
            candidate.cookieHeaders,
            forAccountID: account.id,
            expected: expectedNewEntry,
            sourceLabel: candidate.sourceLabel)
        if ok, let newEntry = ZoomMateScopedCookieStore.load(forAccountID: account.id) {
            return .prepared(entry: newEntry)
        }
        // Fallback: if expected was nil and storeIfCurrent failed due to race, try unconditional store and reload
        // but for phase correctness, treat as storeFailed
        return .storeFailed
    }

    /// Phase 3: finalize after persist succeeded – clear previous if current and await bearer invalidation.
    public static func finalize(
        previousAccountID: String?,
        previousExpected: CookieHeaderCache.Entry?) async
    {
        guard let previousAccountID else { return }
        _ = ZoomMateScopedCookieStore.clearIfCurrent(forAccountID: previousAccountID, expected: previousExpected)
        if let expected = previousExpected,
           let prevHeaders = ZoomMateCookieHeaders.decodeFromStorage(expected.cookieHeader)
        {
            let prevHash = ZoomMateBearerTokenCache.key(forCookieHeaders: prevHeaders)
            let prevBearerKey = ZoomMateBearerTokenCache.key(forAccountID: previousAccountID, cookieHash: prevHash)
            await ZoomMateBearerTokenCache.shared.invalidate(forKey: prevBearerKey)
        }
    }

    /// Phase 3 rollback: clear new entry if persist failed.
    public static func rollback(
        newAccountID: String,
        newEntry: CookieHeaderCache.Entry)
    {
        _ = ZoomMateScopedCookieStore.clearIfCurrent(forAccountID: newAccountID, expected: newEntry)
        if let headers = ZoomMateCookieHeaders.decodeFromStorage(newEntry.cookieHeader) {
            let hash = ZoomMateBearerTokenCache.key(forCookieHeaders: headers)
            let key = ZoomMateBearerTokenCache.key(forAccountID: newAccountID, cookieHash: hash)
            Task { await ZoomMateBearerTokenCache.shared.invalidate(forKey: key) }
        }
    }

    /// Convenience that runs persist between prepare and finalize.
    /// The persist closure must synchronously persist catalog+selection (e.g. CodexBarConfigStore.save).
    public struct SwitchRequest: Sendable {
        public let candidate: ZoomMateDiscoveredCandidate
        public let account: ZoomMateKnownAccountConfig
        public let previousAccountID: String?
        public let previousExpected: CookieHeaderCache.Entry?
        public let expectedNewEntry: CookieHeaderCache.Entry?

        public init(
            candidate: ZoomMateDiscoveredCandidate,
            account: ZoomMateKnownAccountConfig,
            previousAccountID: String?,
            previousExpected: CookieHeaderCache.Entry?,
            expectedNewEntry: CookieHeaderCache.Entry?)
        {
            self.candidate = candidate
            self.account = account
            self.previousAccountID = previousAccountID
            self.previousExpected = previousExpected
            self.expectedNewEntry = expectedNewEntry
        }
    }

    @discardableResult
    public static func switchAccount(
        request: SwitchRequest,
        persist: (inout ProviderConfig) -> Bool) async -> SwitchOutcome
    {
        let prepareResult = Self.prepare(
            candidate: request.candidate,
            account: request.account,
            expectedNewEntry: request.expectedNewEntry)
        switch prepareResult {
        case let .verificationFailed(reason):
            return .verificationFailed(reason)
        case .storeFailed:
            return .storeFailed
        case let .prepared(newEntry):
            var dummy = ProviderConfig(id: .zoommate)
            let persisted = persist(&dummy)
            if !persisted {
                Self.rollback(newAccountID: request.account.id, newEntry: newEntry)
                return .persistFailed
            }
            await Self.finalize(
                previousAccountID: request.previousAccountID,
                previousExpected: request.previousExpected)
            return .succeeded
        }
    }

    /// Legacy convenience without verification, for tests that just need phased ordering.
    public struct LegacySwitchRequest: Sendable {
        public let newAccountID: String
        public let newHeaders: ZoomMateCookieHeaders
        public let newSourceLabel: String
        public let previousAccountID: String?
        public let previousExpected: CookieHeaderCache.Entry?
        public let expectedNewEntry: CookieHeaderCache.Entry?

        public init(
            newAccountID: String,
            newHeaders: ZoomMateCookieHeaders,
            newSourceLabel: String,
            previousAccountID: String?,
            previousExpected: CookieHeaderCache.Entry?,
            expectedNewEntry: CookieHeaderCache.Entry?)
        {
            self.newAccountID = newAccountID
            self.newHeaders = newHeaders
            self.newSourceLabel = newSourceLabel
            self.previousAccountID = previousAccountID
            self.previousExpected = previousExpected
            self.expectedNewEntry = expectedNewEntry
        }
    }

    @discardableResult
    public static func switchAccountLegacy(
        request: LegacySwitchRequest,
        persist: (inout ProviderConfig) -> Bool) async -> Bool
    {
        let ok = ZoomMateScopedCookieStore.storeIfCurrent(
            request.newHeaders,
            forAccountID: request.newAccountID,
            expected: request.expectedNewEntry,
            sourceLabel: request.newSourceLabel)
        if !ok { return false }
        guard let newEntry = ZoomMateScopedCookieStore.load(forAccountID: request.newAccountID) else { return false }
        var dummy = ProviderConfig(id: .zoommate)
        if !persist(&dummy) {
            _ = ZoomMateScopedCookieStore.clearIfCurrent(forAccountID: request.newAccountID, expected: newEntry)
            return false
        }
        await Self.finalize(previousAccountID: request.previousAccountID, previousExpected: request.previousExpected)
        return true
    }
}
