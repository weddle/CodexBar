import Foundation

public enum ZoomMateLegacyMigration {
    public enum MigrateOutcome: Sendable, Equatable {
        case migrated
        case storeFailed
        case persistFailed
        case notMigrated
    }

    /// Migrates a verified legacy unscoped entry to its matched scoped account.
    /// Order: storeIfCurrent scoped -> persist -> clear legacy only after both succeed.
    public static func migrate(
        legacyEntry: CookieHeaderCache.Entry,
        legacyHeaders: ZoomMateCookieHeaders,
        matchedAccount: ZoomMateKnownAccountConfig,
        persist: (inout ProviderConfig) -> Bool) -> MigrateOutcome
    {
        let existingScoped = ZoomMateScopedCookieStore.load(forAccountID: matchedAccount.id)
        var storedByUs = false
        if existingScoped == nil {
            let stored = ZoomMateScopedCookieStore.storeIfCurrent(
                legacyHeaders,
                forAccountID: matchedAccount.id,
                expected: nil,
                sourceLabel: legacyEntry.sourceLabel)
            if !stored {
                return .storeFailed
            }
            storedByUs = true
        }
        guard let scopedEntry = ZoomMateScopedCookieStore.load(forAccountID: matchedAccount.id) else {
            return .storeFailed
        }
        var dummy = ProviderConfig(id: .zoommate)
        let persisted = persist(&dummy)
        if !persisted {
            if storedByUs {
                _ = ZoomMateScopedCookieStore.clearIfCurrent(forAccountID: matchedAccount.id, expected: scopedEntry)
            }
            return .persistFailed
        }
        _ = CookieHeaderCache.clearIfCurrent(provider: .zoommate, scope: nil, expected: legacyEntry)
        return .migrated
    }

    public enum ReconcileOutcome: Sendable, Equatable {
        case clearedLegacy
        case recreatedScopedAndClearedLegacy
        case noOp
        case leftLegacy
    }

    /// Idempotent reconciliation of cache state after migration or on launch.
    public static func reconcile(
        selectedAccountID: String?,
        knownAccounts: [ZoomMateKnownAccountConfig]?,
        legacyEntry: CookieHeaderCache.Entry?,
        isLegacyVerified: Bool,
        persist: ((inout ProviderConfig) -> Bool)? = nil) -> ReconcileOutcome
    {
        guard let selectedAccountID else {
            // No selection: leave legacy in legacy path (single-account legacy)
            return .leftLegacy
        }
        let scopedEntry = ZoomMateScopedCookieStore.load(forAccountID: selectedAccountID)
        let hasScoped = scopedEntry != nil
        let hasLegacy = legacyEntry != nil

        if hasScoped, hasLegacy {
            // Duplicate: clear legacy
            if let legacyEntry {
                _ = CookieHeaderCache.clearIfCurrent(provider: .zoommate, scope: nil, expected: legacyEntry)
            }
            return .clearedLegacy
        } else if !hasScoped, hasLegacy, isLegacyVerified {
            // Missing scoped, verified legacy: recreate scoped then clear legacy
            if let legacyEntry, let headers = ZoomMateCookieHeaders.decodeFromStorage(legacyEntry.cookieHeader) {
                _ = ZoomMateScopedCookieStore.store(
                    headers,
                    forAccountID: selectedAccountID,
                    sourceLabel: legacyEntry.sourceLabel)
                _ = CookieHeaderCache.clearIfCurrent(provider: .zoommate, scope: nil, expected: legacyEntry)
                return .recreatedScopedAndClearedLegacy
            }
            return .noOp
        } else if hasScoped, !hasLegacy {
            return .noOp
        } else if !hasScoped, hasLegacy, !isLegacyVerified {
            return .leftLegacy
        }
        return .noOp
    }

    /// Clears orphaned scoped entries not referenced by knownAccounts.
    public static func clearOrphanedScopes(knownAccounts: [ZoomMateKnownAccountConfig]?) -> CookieHeaderCache
    .ClearSummary {
        let knownIDs = Set(knownAccounts?.map(\.id) ?? [])
        let (keys, enumerationFailed) = self.enumerateZoomMateKeys()
        var cleared = 0
        var failed = 0
        if enumerationFailed { failed += 1 }
        for key in keys {
            // Only consider scoped keys (providerVariant)
            // We need to check if key corresponds to a known account's scoped key
            var isOrphan = true
            for id in knownIDs {
                let expectedKey = KeychainCacheStore.Key.cookie(
                    provider: ProviderInstanceID.zoommate,
                    scopeIdentifier: CookieHeaderCache.Scope.providerVariant(id).isolationIdentifier)
                if key == expectedKey {
                    isOrphan = false
                    break
                }
            }
            // If knownIDs is empty, all scoped keys are orphans
            // Also need to handle legacy global key: not considered orphan here (handled elsewhere)
            // Determine if key is scoped: check if it's not the global key
            let globalKey = KeychainCacheStore.Key.cookie(provider: ProviderInstanceID.zoommate, scopeIdentifier: nil)
            if key == globalKey {
                isOrphan = false
            }
            if isOrphan {
                let result = KeychainCacheStore.clearResult(key: key)
                if result == .removed {
                    cleared += 1
                } else if result == .failed {
                    failed += 1
                }
            }
        }
        return CookieHeaderCache.ClearSummary(clearedCount: cleared, failedCount: failed)
    }

    private static func enumerateZoomMateKeys() -> ([KeychainCacheStore.Key], Bool) {
        let exact = UsageProvider.zoommate.rawValue
        let prefix = "\(UsageProvider.zoommate.rawValue)."
        var keys: [KeychainCacheStore.Key] = []
        var failed = false
        switch KeychainCacheStore.keysResult(category: "cookie") {
        case let .found(all):
            for key in all where key.identifier == exact || key.identifier.hasPrefix(prefix) {
                keys.append(key)
            }
        case .temporarilyUnavailable, .failed:
            failed = true
        }
        // Also include global key for completeness
        let global = KeychainCacheStore.Key.cookie(provider: ProviderInstanceID.zoommate, scopeIdentifier: nil)
        if !keys.contains(global) {
            keys.append(global)
        }
        return (keys, failed)
    }
}

// MARK: - Reset helper

public enum ZoomMateReset {
    public static func resetAll(clearConfig: (inout ProviderConfig) -> Void) {
        var dummy = ProviderConfig(id: .zoommate)
        clearConfig(&dummy)
        _ = CookieHeaderCache.clearAllScopesDetailed(provider: .zoommate)
        Task { await ZoomMateBearerTokenCache.shared.clearAll() }
    }

    /// Clears every ZoomMate cookie-cache scope and the in-memory bearer cache without touching
    /// config selection/catalog. Used by cache-cleanup entry points.
    public static func clearCaches() {
        _ = CookieHeaderCache.clearAllScopesDetailed(provider: .zoommate)
        Task { await ZoomMateBearerTokenCache.shared.clearAll() }
    }

    public static func resetForTesting() async {
        _ = CookieHeaderCache.clearAllScopesDetailed(provider: .zoommate)
        await ZoomMateBearerTokenCache.shared.clearAll()
    }

    public static func clearOrphanedScopes(knownAccounts: [ZoomMateKnownAccountConfig]?) -> CookieHeaderCache
    .ClearSummary {
        ZoomMateLegacyMigration.clearOrphanedScopes(knownAccounts: knownAccounts)
    }
}
