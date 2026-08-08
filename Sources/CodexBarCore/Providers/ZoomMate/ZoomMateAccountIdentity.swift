import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// MARK: - Persisted known-account catalog

public struct ZoomMateKnownAccountConfig: Codable, Sendable, Equatable {
    public let id: String
    public var identityAliases: [String]
    public var displayLabel: String

    public init(id: String, identityAliases: [String], displayLabel: String) {
        self.id = id
        self.identityAliases = identityAliases
        self.displayLabel = displayLabel
    }
}

extension ProviderConfig {
    public var zoomMateSelectedAccountID: String? {
        get { self.extensionValue(forKey: "zoomMateSelectedAccountID") }
        set { self.setExtensionValue(newValue, forKey: "zoomMateSelectedAccountID") }
    }

    public var zoomMateKnownAccounts: [ZoomMateKnownAccountConfig]? {
        get { self.extensionValue(forKey: "zoomMateKnownAccounts") }
        set { self.setExtensionValue(newValue, forKey: "zoomMateKnownAccounts") }
    }

    /// Clears the ZoomMate account catalog and selection. Keychain and bearer
    /// side effects are handled in later stages.
    public mutating func clearZoomMateAccountState() {
        self.zoomMateSelectedAccountID = nil
        self.zoomMateKnownAccounts = nil
    }
}

// MARK: - Discovered candidate

public struct ZoomMateDiscoveredCandidate: Sendable, Equatable {
    public let identityAliases: [String]
    public let displayLabel: String
    public let cookieHeaders: ZoomMateCookieHeaders
    public let sourceLabel: String

    public init(
        identityAliases: [String],
        displayLabel: String,
        cookieHeaders: ZoomMateCookieHeaders,
        sourceLabel: String)
    {
        self.identityAliases = identityAliases
        self.displayLabel = displayLabel
        self.cookieHeaders = cookieHeaders
        self.sourceLabel = sourceLabel
    }

    /// Candidates without any stable identity cannot be persisted, selected, or migrated.
    public var isIdentityUnavailable: Bool {
        self.identityAliases.isEmpty
    }
}

// MARK: - Identity keys

public enum ZoomMateAccountIdentity {
    private static let userDomainPrefix = "zoommate:account:v1:user\0"
    private static let emailDomainPrefix = "zoommate:account:v1:email\0"

    /// Builds `v1:user:<SHA256(...)>` for a trimmed user ID. Returns nil when empty after trimming.
    public static func userIdentityKey(forUserID userID: String) -> String? {
        let trimmed = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let hex = Self.sha256Hex(Self.userDomainPrefix + trimmed)
        return "v1:user:" + hex
    }

    /// Builds `v1:email:<SHA256(...)>` for a normalized email. Reuses `CodexIdentityResolver.normalizeEmail`
    /// exactly: trim + lowercase, no plus/dot handling.
    public static func emailIdentityKey(forEmail email: String) -> String? {
        guard let normalized = CodexIdentityResolver.normalizeEmail(email) else { return nil }
        let hex = Self.sha256Hex(Self.emailDomainPrefix + normalized)
        return "v1:email:" + hex
    }

    /// Convenience: builds the ordered alias list for a candidate. User key is primary when present.
    public static func identityAliases(userID: String?, email: String?) -> [String] {
        var aliases: [String] = []
        if let userID, let key = Self.userIdentityKey(forUserID: userID) {
            aliases.append(key)
        }
        if let email, let key = Self.emailIdentityKey(forEmail: email) {
            aliases.append(key)
        }
        return aliases
    }

    /// Minimal display label for diagnostics/picker. Not persisted as a secret.
    public static func displayLabel(displayName: String?, email: String?) -> String {
        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasName = !(trimmedName?.isEmpty ?? true)
        let hasEmail = !(trimmedEmail?.isEmpty ?? true)
        if hasName, hasEmail {
            return "\(trimmedName!) — \(trimmedEmail!)"
        } else if hasName {
            return trimmedName!
        } else if hasEmail {
            return trimmedEmail!
        } else {
            return "Unknown Account"
        }
    }

    private static func sha256Hex(_ string: String) -> String {
        let data = Data(string.utf8)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Deduplication

public enum ZoomMateAccountDeduplication {
    /// Returns deduplicated candidates preserving importer order. User-ID key is primary;
    /// an email alias is used only when it maps to exactly one user ID. Ambiguous email
    /// aliases never merge candidates. Candidates without any stable identity are excluded.
    public static func deduplicated(_ candidates: [ZoomMateDiscoveredCandidate]) -> [ZoomMateDiscoveredCandidate] {
        let ambiguous = Self.ambiguousEmailKeys(in: candidates)
        var result: [ZoomMateDiscoveredCandidate] = []
        var seenUserKeys = Set<String>()
        var seenEmailKeys = Set<String>()

        for candidate in candidates {
            if candidate.isIdentityUnavailable { continue }

            let userKeys = Set(candidate.identityAliases.filter { $0.hasPrefix("v1:user:") })
            let emailKeys = Set(candidate.identityAliases.filter { $0.hasPrefix("v1:email:") })

            // Primary user-key path
            if let userKey = userKeys.first {
                if seenUserKeys.contains(userKey) { continue }
                // Check for an earlier email-only entry sharing a non-ambiguous email.
                // If found, upgrade that entry in place to include the user key (order-independent alias set).
                var upgradeIndex: Int?
                for emailKey in emailKeys where !ambiguous.contains(emailKey) {
                    if let idx = result.firstIndex(where: { existing in
                        existing.identityAliases.contains(emailKey) &&
                            existing.identityAliases.allSatisfy { !$0.hasPrefix("v1:user:") }
                    }) {
                        upgradeIndex = idx
                        break
                    }
                }
                if let idx = upgradeIndex {
                    var existing = result[idx]
                    let mergedAliases = Self.mergeAliases(
                        existing: existing.identityAliases,
                        incoming: candidate.identityAliases)
                    // Keep earlier cookieHeaders/sourceLabel per importer-order preference, but merge aliases and take
                    // richer label.
                    let upgraded = ZoomMateDiscoveredCandidate(
                        identityAliases: mergedAliases,
                        displayLabel: candidate.displayLabel,
                        cookieHeaders: existing.cookieHeaders,
                        sourceLabel: existing.sourceLabel)
                    result[idx] = upgraded
                    seenUserKeys.insert(userKey)
                    // Email already marked as seen when the email-only entry was inserted.
                    continue
                }
                seenUserKeys.insert(userKey)
                // Record its email keys as seen for later email-only merging decisions
                for key in emailKeys where !ambiguous.contains(key) {
                    seenEmailKeys.insert(key)
                }
                result.append(candidate)
                continue
            }

            // Email-only path
            guard let emailKey = emailKeys.first else { continue }
            if ambiguous.contains(emailKey) {
                // Ambiguous: never merge with user accounts; dedupe identical ambiguous emails among themselves.
                if seenEmailKeys.contains(emailKey) { continue }
                seenEmailKeys.insert(emailKey)
                result.append(candidate)
                continue
            }

            // Non-ambiguous email-only: check merge with existing user entry
            let hasUserWithSameEmail = result.contains { $0.identityAliases.contains(emailKey) }
            if hasUserWithSameEmail { continue }
            if seenEmailKeys.contains(emailKey) { continue }
            seenEmailKeys.insert(emailKey)
            result.append(candidate)
        }

        return result
    }

    /// Email aliases that map to more than one distinct user ID are ambiguous.
    public static func ambiguousEmailKeys(in candidates: [ZoomMateDiscoveredCandidate]) -> Set<String> {
        var emailToUserIDs: [String: Set<String>] = [:]
        for candidate in candidates {
            let userKeys = candidate.identityAliases.filter { $0.hasPrefix("v1:user:") }
            guard let userKey = userKeys.first else { continue }
            let emailKeys = candidate.identityAliases.filter { $0.hasPrefix("v1:email:") }
            for emailKey in emailKeys {
                emailToUserIDs[emailKey, default: []].insert(userKey)
            }
        }
        return Set(emailToUserIDs.filter { $0.value.count > 1 }.keys)
    }

    /// Shared effective-alias matching used by catalog helpers: ambiguous email aliases are ignored for merging.
    static func effectiveAliases(for candidate: ZoomMateDiscoveredCandidate, ambiguous: Set<String>) -> Set<String> {
        Set(candidate.identityAliases.filter { !ambiguous.contains($0) })
    }

    private static func mergeAliases(existing: [String], incoming: [String]) -> [String] {
        var set = Set(existing)
        var ordered = existing
        for alias in incoming where !set.contains(alias) {
            ordered.append(alias)
            set.insert(alias)
        }
        return ordered
    }
}

// MARK: - Catalog helpers

public enum ZoomMateAccountCatalog {
    /// Applies discovery results to the persisted known-account catalog.
    ///
    /// - Parameters:
    ///   - existing: Current catalog (nil or empty means none).
    ///   - selectedAccountID: Persisted selection identifier.
    ///   - discovered: Already deduplicated discovered candidates.
    ///   - isCompleteDiscovery: True when discovery was fully successful; false for partial/transient failure.
    /// - Returns: Updated catalog, or nil when empty (so the extension value is cleared).
    public static func updatedKnownAccounts(
        existing: [ZoomMateKnownAccountConfig]?,
        selectedAccountID: String?,
        discovered: [ZoomMateDiscoveredCandidate],
        isCompleteDiscovery: Bool) -> [ZoomMateKnownAccountConfig]?
    {
        let validDiscovered = discovered.filter { !$0.isIdentityUnavailable }
        // Ambiguous handling for matching
        let ambiguous = ZoomMateAccountDeduplication.ambiguousEmailKeys(in: validDiscovered)

        var catalog = existing ?? []
        var aliasToIndex: [String: Int] = [:]
        for (idx, entry) in catalog.enumerated() {
            for alias in entry.identityAliases where aliasToIndex[alias] == nil {
                aliasToIndex[alias] = idx
            }
        }

        var matchedIndices = Set<Int>()
        var newEntries: [ZoomMateKnownAccountConfig] = []

        for candidate in validDiscovered {
            let effective = ZoomMateAccountDeduplication.effectiveAliases(for: candidate, ambiguous: ambiguous)
            var matchedIdx: Int?
            // Try to match via any effective alias
            for alias in effective {
                if let idx = aliasToIndex[alias] {
                    matchedIdx = idx
                    break
                }
            }
            // If effective was empty (all aliases ambiguous) fall back to exact match
            if matchedIdx == nil, effective.isEmpty {
                for (idx, entry) in catalog.enumerated()
                    where Set(entry.identityAliases) == Set(candidate.identityAliases)
                {
                    matchedIdx = idx
                    break
                }
            }

            if let idx = matchedIdx {
                // Enrich existing entry with any new aliases and latest label.
                var entry = catalog[idx]
                let mergedAliases = Self.mergedAliases(
                    existing: entry.identityAliases,
                    incoming: candidate.identityAliases)
                if mergedAliases != entry.identityAliases || entry.displayLabel != candidate.displayLabel {
                    entry.identityAliases = mergedAliases
                    entry.displayLabel = candidate.displayLabel
                    catalog[idx] = entry
                    // Rebuild alias index for enriched aliases
                    for alias in mergedAliases where aliasToIndex[alias] == nil {
                        aliasToIndex[alias] = idx
                    }
                }
                matchedIndices.insert(idx)
            } else {
                // New account: generate a stable-ish but random ID; callers may inject deterministic IDs in tests via
                // helper.
                let newID = UUID().uuidString.lowercased()
                let newEntry = ZoomMateKnownAccountConfig(
                    id: newID,
                    identityAliases: candidate.identityAliases,
                    displayLabel: candidate.displayLabel)
                newEntries.append(newEntry)
            }
        }

        if isCompleteDiscovery {
            // Fully successful: replace missing unselected entries, retain missing selected.
            var pruned: [ZoomMateKnownAccountConfig] = []
            for (idx, entry) in catalog.enumerated() {
                let isMatched = matchedIndices.contains(idx)
                let isSelected = entry.id == selectedAccountID
                if isMatched || isSelected {
                    pruned.append(entry)
                }
            }
            pruned.append(contentsOf: newEntries)
            return pruned.isEmpty ? nil : pruned
        } else {
            // Partial / transient: only merge newly verified, never prune.
            var merged = catalog
            merged.append(contentsOf: newEntries)
            return merged.isEmpty ? nil : merged
        }
    }

    /// Merges new verified accounts without pruning, regardless of completeness.
    public static func merging(
        existing: [ZoomMateKnownAccountConfig]?,
        discovered: [ZoomMateDiscoveredCandidate]) -> [ZoomMateKnownAccountConfig]?
    {
        self.updatedKnownAccounts(
            existing: existing,
            selectedAccountID: nil,
            discovered: discovered,
            isCompleteDiscovery: false)
    }

    /// Helper that also enriches aliases deterministically for testing with supplied ID factory.
    static func updatedKnownAccounts(
        existing: [ZoomMateKnownAccountConfig]?,
        selectedAccountID: String?,
        discovered: [ZoomMateDiscoveredCandidate],
        isCompleteDiscovery: Bool,
        makeID: () -> String) -> [ZoomMateKnownAccountConfig]?
    {
        let validDiscovered = discovered.filter { !$0.isIdentityUnavailable }
        let ambiguous = ZoomMateAccountDeduplication.ambiguousEmailKeys(in: validDiscovered)
        var catalog = existing ?? []
        var aliasToIndex: [String: Int] = [:]
        for (idx, entry) in catalog.enumerated() {
            for alias in entry.identityAliases where aliasToIndex[alias] == nil {
                aliasToIndex[alias] = idx
            }
        }
        var matchedIndices = Set<Int>()
        var newEntries: [ZoomMateKnownAccountConfig] = []
        for candidate in validDiscovered {
            let effective = ZoomMateAccountDeduplication.effectiveAliases(for: candidate, ambiguous: ambiguous)
            var matchedIdx: Int?
            for alias in effective {
                if let idx = aliasToIndex[alias] {
                    matchedIdx = idx
                    break
                }
            }
            if matchedIdx == nil, effective.isEmpty {
                for (idx, entry) in catalog.enumerated()
                    where Set(entry.identityAliases) == Set(candidate.identityAliases)
                {
                    matchedIdx = idx
                    break
                }
            }
            if let idx = matchedIdx {
                var entry = catalog[idx]
                let mergedAliases = Self.mergedAliases(
                    existing: entry.identityAliases,
                    incoming: candidate.identityAliases)
                if mergedAliases != entry.identityAliases || entry.displayLabel != candidate.displayLabel {
                    entry.identityAliases = mergedAliases
                    entry.displayLabel = candidate.displayLabel
                    catalog[idx] = entry
                    for alias in mergedAliases where aliasToIndex[alias] == nil {
                        aliasToIndex[alias] = idx
                    }
                }
                matchedIndices.insert(idx)
            } else {
                let newEntry = ZoomMateKnownAccountConfig(
                    id: makeID(),
                    identityAliases: candidate.identityAliases,
                    displayLabel: candidate.displayLabel)
                newEntries.append(newEntry)
            }
        }
        if isCompleteDiscovery {
            var pruned: [ZoomMateKnownAccountConfig] = []
            for (idx, entry) in catalog.enumerated()
                where matchedIndices.contains(idx) || entry.id == selectedAccountID
            {
                pruned.append(entry)
            }
            pruned.append(contentsOf: newEntries)
            return pruned.isEmpty ? nil : pruned
        } else {
            var merged = catalog
            merged.append(contentsOf: newEntries)
            return merged.isEmpty ? nil : merged
        }
    }

    private static func mergedAliases(existing: [String], incoming: [String]) -> [String] {
        var set = Set(existing)
        var ordered = existing
        for alias in incoming where !set.contains(alias) {
            ordered.append(alias)
            set.insert(alias)
        }
        return ordered
    }
}

// MARK: - Authoritative resolver

public struct ZoomMateResolvedAccount: Sendable, Equatable {
    public let account: ZoomMateKnownAccountConfig
    public let candidate: ZoomMateDiscoveredCandidate
}

public struct ZoomMateAccountResolution: Sendable, Equatable {
    public let resolvedAccounts: [ZoomMateResolvedAccount]
    public let updatedKnownAccounts: [ZoomMateKnownAccountConfig]
    public let selectedAccount: ZoomMateResolvedAccount?
    public let isCompleteDiscovery: Bool
    public let ambiguousCandidateCount: Int
}

public enum ZoomMateIdentityVerdict: Sendable, Equatable {
    case valid
    case identityUnavailable
    case ambiguous
    case mismatch
}

public struct ZoomMateSelectedAccountContext: Sendable {
    public let account: ZoomMateKnownAccountConfig
    fileprivate let componentUsersByEmail: [String: Set<String>]
}

public struct ZoomMateSelectableAccount: Sendable, Equatable {
    public let account: ZoomMateKnownAccountConfig
    fileprivate let identityAliases: Set<String>

    fileprivate init(account: ZoomMateKnownAccountConfig) {
        self.account = account
        self.identityAliases = Set(account.identityAliases)
    }
}

public enum ZoomMateKnownAccountCatalogState: Sendable, Equatable {
    case absent
    case valid([ZoomMateKnownAccountConfig])
    case invalid
}

public struct ZoomMatePersistedAccountState: Sendable, Equatable {
    public let selectedAccountID: String?
    public let catalog: ZoomMateKnownAccountCatalogState
    public let resetPending: Bool
    public let credentialGeneration: Int64
    public let isStructurallyValid: Bool

    public init(
        selectedAccountID: String?,
        catalog: ZoomMateKnownAccountCatalogState,
        resetPending: Bool = false,
        credentialGeneration: Int64 = 0,
        isStructurallyValid: Bool? = nil)
    {
        self.selectedAccountID = selectedAccountID
        self.catalog = catalog
        self.resetPending = resetPending
        self.credentialGeneration = credentialGeneration
        self.isStructurallyValid = isStructurallyValid ?? Self.validate(
            selectedAccountID: selectedAccountID,
            catalog: catalog,
            resetPending: resetPending,
            credentialGeneration: credentialGeneration)
    }

    private static func validate(
        selectedAccountID: String?,
        catalog: ZoomMateKnownAccountCatalogState,
        resetPending: Bool,
        credentialGeneration: Int64) -> Bool
    {
        guard credentialGeneration >= 0, credentialGeneration < Int64.max else { return false }
        switch catalog {
        case .absent:
            return selectedAccountID == nil && !resetPending
        case .invalid:
            return false
        case let .valid(accounts):
            guard accounts.allSatisfy({ !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                return false
            }
            if let selectedAccountID {
                return accounts.contains { $0.id == selectedAccountID }
            }
            return true
        }
    }
}

public enum ZoomMateAccountResolver {
    public static func resolve(
        candidates: [ZoomMateDiscoveredCandidate],
        existing: [ZoomMateKnownAccountConfig]?,
        selectedAccountID: String?,
        isCompleteDiscovery: Bool,
        unresolvedIdentityCount: Int = 0,
        preferredCookieHash: String? = nil,
        makeID: (Set<String>) -> String = { used in
            var id = UUID().uuidString
            while used.contains(id) {
                id = UUID().uuidString
            }
            return id
        }) -> ZoomMateAccountResolution
    {
        let catalog = existing ?? []
        let usedIDs = Set(catalog.map(\.id).filter { !$0.isEmpty } + [selectedAccountID].compactMap(\.self))
        let validCatalog = catalog.filter(Self.isWellFormed)
        let allRecords = validCatalog + candidates.map { ZoomMateKnownAccountConfig(
            id: "",
            identityAliases: $0.identityAliases,
            displayLabel: $0.displayLabel) }
        let componentUsers = Self.emailComponents(in: allRecords)
        var mutableCatalog = validCatalog
        var resolved: [ZoomMateResolvedAccount] = []
        var matchedIDs = Set<String>()
        var ambiguous = 0
        var allocatedIDs = usedIDs

        for candidate in candidates {
            guard Self.isWellFormed(candidate) else {
                ambiguous += 1
                continue
            }
            let verdict = Self.matchingAccount(
                aliases: candidate.identityAliases,
                accounts: mutableCatalog,
                componentUsers: componentUsers)
            switch verdict {
            case let .match(index):
                let old = mutableCatalog[index]
                let merged = ZoomMateKnownAccountConfig(
                    id: old.id,
                    identityAliases: Self.mergeAliases(old.identityAliases, candidate.identityAliases),
                    displayLabel: candidate.displayLabel)
                mutableCatalog[index] = merged
                matchedIDs.insert(old.id)
                resolved.append(ZoomMateResolvedAccount(account: merged, candidate: candidate))
            case .valid, .ambiguous, .unavailable, .mismatch:
                ambiguous += 1
            case .none:
                let id = makeID(allocatedIDs)
                guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !allocatedIDs.contains(id) else {
                    ambiguous += 1
                    continue
                }
                allocatedIDs.insert(id)
                let account = ZoomMateKnownAccountConfig(
                    id: id,
                    identityAliases: candidate.identityAliases,
                    displayLabel: candidate.displayLabel)
                mutableCatalog.append(account)
                matchedIDs.insert(id)
                resolved.append(ZoomMateResolvedAccount(account: account, candidate: candidate))
            }
        }

        if isCompleteDiscovery, unresolvedIdentityCount == 0, ambiguous == 0 {
            mutableCatalog = mutableCatalog.filter { matchedIDs.contains($0.id) || $0.id == selectedAccountID }
        }
        let selected = resolved.first { $0.account.id == selectedAccountID }
        return ZoomMateAccountResolution(
            resolvedAccounts: resolved,
            updatedKnownAccounts: mutableCatalog,
            selectedAccount: selected,
            isCompleteDiscovery: isCompleteDiscovery && unresolvedIdentityCount == 0 && ambiguous == 0,
            ambiguousCandidateCount: ambiguous)
    }

    static func selectedContext(
        accountID: String,
        catalog: [ZoomMateKnownAccountConfig]) -> ZoomMateSelectedAccountContext?
    {
        guard let account = catalog.first(where: { $0.id == accountID }), isWellFormed(account) else { return nil }
        return ZoomMateSelectedAccountContext(
            account: account,
            componentUsersByEmail: Self.emailComponents(in: catalog))
    }

    public static func selectableAccounts(in catalog: [ZoomMateKnownAccountConfig]) -> [ZoomMateSelectableAccount] {
        catalog.filter(self.isWellFormed).map(ZoomMateSelectableAccount.init)
    }

    static func revalidate(_ choice: ZoomMateSelectableAccount, in catalog: [ZoomMateKnownAccountConfig]) -> Bool {
        guard let account = catalog.first(where: { $0.id == choice.account.id }),
              isWellFormed(account) else { return false }
        return Set(account.identityAliases) == choice.identityAliases
    }

    static func verify(
        candidateAliases: [String],
        against selected: ZoomMateSelectedAccountContext) -> ZoomMateIdentityVerdict
    {
        guard self.isWellFormed(candidateAliases) else { return .identityUnavailable }
        switch self.aliasMatch(candidateAliases, selected.account.identityAliases) {
        case .valid, .match:
            return .valid
        case .ambiguous:
            return .ambiguous
        case .mismatch, .none, .unavailable:
            return .mismatch
        }
    }

    private enum Match {
        case match(Int)
        case valid
        case none
        case ambiguous
        case unavailable
        case mismatch
    }

    private static func matchingAccount(
        aliases: [String],
        accounts: [ZoomMateKnownAccountConfig],
        componentUsers: [String: Set<String>]) -> Match
    {
        let users = Set(aliases.filter { $0.hasPrefix("v1:user:") })
        let emails = Set(aliases.filter { $0.hasPrefix("v1:email:") })
        if users.count > 1 || (users.isEmpty && emails.isEmpty) { return .unavailable }
        if let index = accounts
            .firstIndex(where: { Set($0.identityAliases.filter { $0.hasPrefix("v1:user:") }) == users && !users.isEmpty
            })
        {
            let accountUsers = Set(accounts[index].identityAliases.filter { $0.hasPrefix("v1:user:") })
            if accountUsers != users { return .mismatch }
            return .match(index)
        }
        guard users.isEmpty else { return .none }
        let componentUsers = Set(emails.flatMap { componentUsers[$0] ?? [] })
        guard componentUsers.count <= 1 else { return .ambiguous }
        if let index = accounts.firstIndex(where: {
            let accountEmails = Set($0.identityAliases.filter { $0.hasPrefix("v1:email:") })
            return !accountEmails.isDisjoint(with: emails)
        }) {
            return .match(index)
        }
        return .none
    }

    private static func aliasMatch(_ lhs: [String], _ rhs: [String]) -> Match {
        let lUsers = Set(lhs.filter { $0.hasPrefix("v1:user:") })
        let rUsers = Set(rhs.filter { $0.hasPrefix("v1:user:") })
        guard lUsers.count <= 1, rUsers.count <= 1 else { return .mismatch }
        if !lUsers.isEmpty && !rUsers.isEmpty { return lUsers == rUsers ? .valid : .mismatch }
        return Set(lhs).isDisjoint(with: Set(rhs)) ? .mismatch : .valid
    }

    private static func isWellFormed(_ candidate: ZoomMateDiscoveredCandidate) -> Bool {
        self.isWellFormed(candidate.identityAliases)
    }

    private static func isWellFormed(_ account: ZoomMateKnownAccountConfig) -> Bool {
        !account.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && self
            .isWellFormed(account.identityAliases)
    }

    private static func isWellFormed(_ aliases: [String]) -> Bool {
        let users = aliases.filter { $0.hasPrefix("v1:user:") }
        let emails = aliases.filter { $0.hasPrefix("v1:email:") }
        return users.count == 1 || users.isEmpty && !emails.isEmpty
    }

    private static func emailComponents(in records: [ZoomMateKnownAccountConfig]) -> [String: Set<String>] {
        var graph: [String: Set<String>] = [:]
        for record in records {
            let emails = record.identityAliases.filter { $0.hasPrefix("v1:email:") }
            for email in emails {
                graph[email, default: []].formUnion(emails)
            }
        }
        var result: [String: Set<String>] = [:]
        for email in graph.keys {
            var seen = Set<String>()
            var pending = [email]
            while let current = pending.popLast(), seen.insert(current).inserted {
                pending.append(contentsOf: graph[current] ?? [])
            }
            result[email] = Set(records.filter {
                !Set($0.identityAliases.filter { $0.hasPrefix("v1:email:") }).isDisjoint(with: seen)
            }.flatMap { $0.identityAliases.filter { $0.hasPrefix("v1:user:") } })
        }
        return result
    }

    private static func mergeAliases(_ old: [String], _ new: [String]) -> [String] {
        var result = old
        for alias in new where !result.contains(alias) {
            result.append(alias)
        }
        return result
    }
}
