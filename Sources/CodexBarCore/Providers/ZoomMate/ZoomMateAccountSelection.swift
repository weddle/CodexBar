import Foundation

// MARK: - Selection/adoption transaction

public enum ZoomMateAccountSelection {
    public enum Outcome: Sendable, Equatable {
        case adopted
        case persistFailed
        case verificationFailed(ZoomMateIdentityVerification.AdoptionOutcome)
        case storeFailed
        case unchanged
    }

    /// Performs the full adoption transaction for a candidate.
    /// - Parameters:
    ///   - candidate: The discovered candidate to adopt.
    ///   - knownAccount: The known account record for the candidate (must have matching aliases).
    ///   - catalog: The updated catalog (including knownAccount if new).
    ///   - selectedAccountID: The new selection ID to persist (knownAccount.id).
    ///   - previousAccountID: The previous selection ID, if any.
    ///   - previousExpected: The expected previous scoped entry for CAS clear.
    ///   - expectedNewEntry: The expected new scoped entry before store (for CAS).
    ///   - persist: Synchronous persist closure that mutates ProviderConfig and returns true on success (must be
    /// CodexBarConfigStore.save in prod).
    public struct AdoptionRequest: Sendable {
        public let candidate: ZoomMateDiscoveredCandidate
        public let knownAccount: ZoomMateKnownAccountConfig
        public let catalog: [ZoomMateKnownAccountConfig]?
        public let selectedAccountID: String
        public let previousAccountID: String?
        public let previousExpected: CookieHeaderCache.Entry?
        public let expectedNewEntry: CookieHeaderCache.Entry?

        public init(
            candidate: ZoomMateDiscoveredCandidate,
            knownAccount: ZoomMateKnownAccountConfig,
            catalog: [ZoomMateKnownAccountConfig]?,
            selectedAccountID: String,
            previousAccountID: String?,
            previousExpected: CookieHeaderCache.Entry?,
            expectedNewEntry: CookieHeaderCache.Entry?)
        {
            self.candidate = candidate
            self.knownAccount = knownAccount
            self.catalog = catalog
            self.selectedAccountID = selectedAccountID
            self.previousAccountID = previousAccountID
            self.previousExpected = previousExpected
            self.expectedNewEntry = expectedNewEntry
        }
    }

    @MainActor public static func adopt(
        request: AdoptionRequest,
        persist: @MainActor @Sendable (inout ProviderConfig) -> Bool) async -> Outcome
    {
        // 1. Verify
        let verification = ZoomMateIdentityVerification.verifyAdoption(
            mintedAliases: request.candidate.identityAliases,
            account: request.knownAccount,
            existingEntry: request.expectedNewEntry,
            incomingHeaders: request.candidate.cookieHeaders)
        switch verification {
        case .mismatch:
            return .verificationFailed(.mismatch)
        case .identityUnavailable:
            return .verificationFailed(.identityUnavailable)
        case .keepExisting:
            // Identity missing on unchanged cookie: keep ownership, no store needed, but still persist catalog if
            // needed
            // For adoption, keepExisting still counts as valid if we are adopting same cookie? Treat as adopted
            break
        case .valid:
            break
        }

        // 2. StoreIfCurrent new scoped
        if case .keepExisting = verification {
            // No need to store, but we have existing entry already
        } else {
            let stored = ZoomMateScopedCookieStore.storeIfCurrent(
                request.candidate.cookieHeaders,
                forAccountID: request.knownAccount.id,
                expected: request.expectedNewEntry,
                sourceLabel: request.candidate.sourceLabel)
            if !stored {
                return .storeFailed
            }
        }
        guard let newEntry = ZoomMateScopedCookieStore.load(forAccountID: request.knownAccount.id) else {
            return .storeFailed
        }

        // 3. Persist catalog + selection synchronously
        var config = ProviderConfig(id: .zoommate)
        config.zoomMateKnownAccounts = request.catalog
        config.zoomMateSelectedAccountID = request.selectedAccountID
        let persisted = persist(&config)
        if !persisted {
            // Rollback new entry if current
            _ = ZoomMateScopedCookieStore.clearIfCurrent(forAccountID: request.knownAccount.id, expected: newEntry)
            // Also invalidate its bearer
            let hash = ZoomMateBearerTokenCache.key(forCookieHeaders: request.candidate.cookieHeaders)
            let key = ZoomMateBearerTokenCache.key(forAccountID: request.knownAccount.id, cookieHash: hash)
            await ZoomMateBearerTokenCache.shared.invalidate(forKey: key)
            return .persistFailed
        }

        // 4. Finalize previous on success
        if let previousAccountID = request.previousAccountID, previousAccountID != request.knownAccount.id {
            await ZoomMateScopedAdoption.finalize(
                previousAccountID: previousAccountID,
                previousExpected: request.previousExpected)
        }
        return .adopted
    }

    /// Simplified adopt for tests where catalog persistence is mocked.
    public static func adoptForTesting(
        request: AdoptionRequest,
        persistResult: Bool) async -> Outcome
    {
        await self.adopt(request: request, persist: { _ in persistResult })
    }
}
