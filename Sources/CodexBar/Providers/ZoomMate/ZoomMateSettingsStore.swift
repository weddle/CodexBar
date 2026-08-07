import CodexBarCore
import Foundation

extension SettingsStore {
    var zoomMateCookieHeader: String {
        get { self.configSnapshot.providerConfig(for: .zoommate)?.sanitizedCookieHeader ?? "" }
        set {
            self.updateProviderConfig(provider: .zoommate) { entry in
                entry.cookieHeader = self.normalizedConfigValue(newValue)
            }
            self.logSecretUpdate(provider: .zoommate, field: "cookieHeader", value: newValue)
        }
    }

    var zoomMateCookieSource: ProviderCookieSource {
        get { self.resolvedCookieSource(provider: .zoommate, fallback: .auto) }
        set {
            self.updateProviderConfig(provider: .zoommate) { entry in
                entry.cookieSource = newValue
            }
            self.logProviderModeChange(provider: .zoommate, field: "cookieSource", value: newValue.rawValue)
        }
    }
}

extension SettingsStore {
    func zoomMateSettingsSnapshot(
        tokenOverride: TokenAccountOverride?) -> ProviderSettingsSnapshot.ZoomMateProviderSettings
    {
        let resolved = ProviderCookieSettingsResolver.resolve(
            provider: .zoommate,
            configuredSource: self.zoomMateCookieSource,
            configuredHeader: self.zoomMateCookieHeader,
            selectedAccount: ProviderTokenAccountSelection.selectedAccount(
                provider: .zoommate,
                settings: self,
                override: tokenOverride))
        return ZoomMateProviderSettings(
            cookieSource: resolved.cookieSource,
            manualCookieHeader: resolved.manualCookieHeader,
            selectedAccountID: self.configSnapshot.providerConfig(for: .zoommate)?.zoomMateSelectedAccountID,
            knownAccounts: self.configSnapshot.providerConfig(for: .zoommate)?.zoomMateKnownAccounts)
    }
}

extension SettingsStore {
    var zoomMateSelectedAccountID: String? {
        get { self.configSnapshot.providerConfig(for: .zoommate)?.zoomMateSelectedAccountID }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = (trimmed?.isEmpty ?? true) ? nil : trimmed
            self.updateProviderConfig(provider: .zoommate) { entry in
                entry.zoomMateSelectedAccountID = cleaned
            }
            if let cleaned {
                self.logProviderModeChange(provider: .zoommate, field: "selectedAccountID", value: cleaned)
            } else {
                self.logProviderModeChange(provider: .zoommate, field: "selectedAccountID", value: "nil")
            }
        }
    }
}

extension SettingsStore {
    var zoomMateKnownAccounts: [ZoomMateKnownAccountConfig]? {
        get { self.configSnapshot.providerConfig(for: .zoommate)?.zoomMateKnownAccounts }
        set {
            self.updateProviderConfig(provider: .zoommate) { entry in
                entry.zoomMateKnownAccounts = newValue
            }
            self.logProviderModeChange(
                provider: .zoommate,
                field: "knownAccounts",
                value: newValue?.count.description ?? "nil")
        }
    }
}
