import AppKit
import CodexBarCore
import Foundation
import SwiftUI

struct ZoomMateProviderImplementation: ProviderImplementation {
    let id: UsageProvider = .zoommate

    /// ZoomMate is a web-cookie provider with no CLI/version detector, so the default detail line
    /// ("zoommate not detected") would misleadingly read as "provider not found". Match the other
    /// web-cookie providers (Cursor, Perplexity, Manus, …) and surface the source instead.
    @MainActor
    func presentation(context _: ProviderPresentationContext) -> ProviderPresentation {
        ProviderPresentation { _ in "web" }
    }

    @MainActor
    func observeSettings(_ settings: SettingsStore) {
        _ = settings.zoomMateCookieSource
        _ = settings.zoomMateCookieHeader
        _ = settings.zoomMateSelectedAccountID
        _ = settings.configSnapshot.providerConfig(for: .zoommate)?.zoomMateKnownAccounts
    }

    @MainActor
    func settingsSnapshot(context: ProviderSettingsSnapshotContext) -> ProviderSettingsSnapshotContribution? {
        .zoommate(context.settings.zoomMateSettingsSnapshot(tokenOverride: context.tokenOverride))
    }

    @MainActor
    func settingsPickers(context: ProviderSettingsContext) -> [ProviderSettingsPickerDescriptor] {
        let cookiePicker = self.makeCookieSourcePicker(context: context)
        let accountPicker = self.makeAccountPicker(context: context)
        return [cookiePicker, accountPicker].compactMap(\.self)
    }

    @MainActor
    private func makeCookieSourcePicker(
        context: ProviderSettingsContext) -> ProviderSettingsPickerDescriptor?
    {
        let cookieBinding = Binding(
            get: { context.settings.zoomMateCookieSource.rawValue },
            set: { raw in
                context.settings.zoomMateCookieSource = ProviderCookieSource(rawValue: raw) ?? .auto
            })
        let cookieOptions = ProviderCookieSourceUI.options(
            allowsOff: false,
            keychainDisabled: context.settings.debugDisableKeychainAccess)
        let cookieSubtitle: () -> String? = {
            ProviderCookieSourceUI.subtitle(
                source: context.settings.zoomMateCookieSource,
                keychainDisabled: context.settings.debugDisableKeychainAccess,
                auto: "Automatically signs in using your ZoomMate session cookies from Chrome.",
                manual: "Paste a cURL capture from the ZoomMate AI credit usage page.",
                off: "Paste a cURL capture from the ZoomMate AI credit usage page.")
        }
        return ProviderSettingsPickerDescriptor(
            id: "zoommate-cookie-source",
            title: "Cookie source",
            subtitle: "Automatically signs in using your ZoomMate session cookies from Chrome.",
            dynamicSubtitle: cookieSubtitle,
            binding: cookieBinding,
            options: cookieOptions,
            isVisible: nil,
            onChange: nil,
            trailingText: { self.cookieSourceTrailingText(context: context) },
            trailingActions: [
                ProviderCookieRefreshAction.descriptor(
                    provider: .zoommate,
                    cookieSource: { context.settings.zoomMateCookieSource },
                    context: context),
            ])
    }

    @MainActor
    private func makeAccountPicker(
        context: ProviderSettingsContext) -> ProviderSettingsPickerDescriptor?
    {
        let isAutomatic = context.settings.zoomMateCookieSource == .auto
        let knownAccounts = context.settings.zoomMateKnownAccounts ?? []
        let selectedID = context.settings.zoomMateSelectedAccountID
        let isVisible: () -> Bool = {
            guard isAutomatic else { return false }
            if knownAccounts.isEmpty { return false }
            if knownAccounts.count == 1, selectedID == knownAccounts.first?.id { return false }
            return true
        }
        let hidePersonalInfo = context.settings.hidePersonalInfo
        let accountOptions: [ProviderSettingsPickerOption] = knownAccounts.enumerated().map { index, account in
            let title = hidePersonalInfo ? "Account \(index + 1)" : account.displayLabel
            return ProviderSettingsPickerOption(id: account.id, title: title)
        }
        let accountBinding = Binding<String>(
            get: { context.settings.zoomMateSelectedAccountID ?? "" },
            set: { newValue in
                context.settings.zoomMateSelectedAccountID = newValue.isEmpty ? nil : newValue
            })
        return ProviderSettingsPickerDescriptor(
            id: "zoommate-account",
            title: "ZoomMate account",
            subtitle: "Choose which ZoomMate account to display.",
            binding: accountBinding,
            options: accountOptions,
            isVisible: isVisible,
            isEnabled: { !context.store.refreshingProviders.contains(.zoommate) },
            onChange: { newID in
                await self.handleAccountPickerChange(
                    newID: newID, context: context, knownAccounts: knownAccounts, selectedID: selectedID)
            },
            trailingText: { self.accountPickerTrailingText(context: context) })
    }

    @MainActor
    private func cookieSourceTrailingText(context: ProviderSettingsContext) -> String? {
        let knownAccounts = context.settings.zoomMateKnownAccounts ?? []
        if let selected = context.settings.zoomMateSelectedAccountID,
           let entry = ZoomMateScopedCookieStore.load(forAccountID: selected)
        {
            let when = entry.storedAt.relativeDescription()
            if let account = knownAccounts.first(where: { $0.id == selected }) {
                let hidePersonalInfo = context.settings.hidePersonalInfo
                let label = hidePersonalInfo
                    ? "Account \((knownAccounts.firstIndex(where: { $0.id == selected }) ?? 0) + 1)"
                    : account.displayLabel
                return "\(label) • \(when)"
            }
            return when
        }
        return ProviderCookieRefreshAction.trailingText(
            provider: .zoommate,
            cookieSource: context.settings.zoomMateCookieSource,
            context: context)
    }

    @MainActor
    private func accountPickerTrailingText(context: ProviderSettingsContext) -> String? {
        let knownAccounts = context.settings.zoomMateKnownAccounts ?? []
        guard let selected = context.settings.zoomMateSelectedAccountID,
              let account = knownAccounts.first(where: { $0.id == selected }),
              let entry = ZoomMateScopedCookieStore.load(forAccountID: selected) else { return nil }
        let when = entry.storedAt.relativeDescription()
        let hidePersonalInfo = context.settings.hidePersonalInfo
        let label = hidePersonalInfo
            ? "Account \((knownAccounts.firstIndex(where: { $0.id == selected }) ?? 0) + 1)"
            : account.displayLabel
        return "\(label) • \(when)"
    }

    @MainActor
    private func handleAccountPickerChange(
        newID: String,
        context: ProviderSettingsContext,
        knownAccounts: [ZoomMateKnownAccountConfig],
        selectedID: String?) async
    {
        guard !newID.isEmpty, newID != selectedID else { return }
        guard let account = knownAccounts.first(where: { $0.id == newID }) else { return }
        context.setStatusText("zoommate-account", "Switching…")
        await ProviderInteractionContext.$current.withValue(.userInitiated) {
            let browserDetection = BrowserDetection(cacheTTL: 0)
            let sessions: [ZoomMateCookieImporter.SessionInfo]
            do {
                sessions = try ZoomMateCookieImporter.importSessions(browserDetection: browserDetection)
            } catch {
                context.setStatusText("zoommate-account", "Failed to read Chrome")
                context.settings.zoomMateSelectedAccountID = selectedID
                return
            }
            let discoverySessions = sessions.map {
                ZoomMateDiscoverySession(cookieHeaders: $0.cookieHeaders, sourceLabel: $0.sourceLabel)
            }
            let result = await ZoomMateAccountDiscoveryCoordinator.discover(
                sessions: discoverySessions,
                selectedAccountID: newID,
                knownAccounts: knownAccounts,
                transport: ProviderHTTPClient.shared)
            guard let candidate = result.candidates.first(where: { cand in
                !Set(cand.identityAliases).isDisjoint(with: account.identityAliases)
            }) ?? result.resolvedCandidate else {
                context.setStatusText("zoommate-account", "Account not found")
                context.settings.zoomMateSelectedAccountID = selectedID
                return
            }
            let previousID = selectedID
            let previousEntry = previousID.flatMap { ZoomMateScopedCookieStore.load(forAccountID: $0) }
            let expectedNew = ZoomMateScopedCookieStore.load(forAccountID: account.id)
            let request = ZoomMateAccountSelection.AdoptionRequest(
                candidate: candidate,
                knownAccount: account,
                catalog: result.updatedKnownAccounts,
                selectedAccountID: account.id,
                previousAccountID: previousID,
                previousExpected: previousEntry,
                expectedNewEntry: expectedNew)
            let outcome = await ZoomMateAccountSelection.adopt(
                request: request,
                persist: { @MainActor providerConfig in
                    var newConfig = context.settings.config
                    newConfig.setProviderConfig(providerConfig)
                    do {
                        try context.settings.configStore.save(newConfig)
                        context.settings.config = newConfig
                        return true
                    } catch { return false }
                })
            switch outcome {
            case .adopted:
                context.setStatusText("zoommate-account", nil)
                await context.store.refreshProvider(.zoommate)
            case .verificationFailed, .storeFailed, .persistFailed:
                context.setStatusText("zoommate-account", "Failed to switch")
                context.settings.zoomMateSelectedAccountID = selectedID
            case .unchanged:
                context.setStatusText("zoommate-account", nil)
            }
        }
    }

    @MainActor
    func settingsActions(context: ProviderSettingsContext) -> [ProviderSettingsActionsDescriptor] {
        guard context.settings.zoomMateCookieSource == .auto else { return [] }
        let discoverAction = ProviderSettingsActionDescriptor(
            id: "zoommate-discover-accounts",
            title: "Discover accounts",
            style: .bordered,
            isVisible: { context.settings.zoomMateCookieSource == .auto },
            perform: {
                context.setStatusText("zoommate-discover", "Discovering…")
                await ProviderInteractionContext.$current.withValue(.userInitiated) {
                    let browserDetection = BrowserDetection(cacheTTL: 0)
                    let sessions: [ZoomMateCookieImporter.SessionInfo]
                    do {
                        sessions = try ZoomMateCookieImporter.importSessions(browserDetection: browserDetection)
                    } catch {
                        context.setStatusText("zoommate-discover", "Failed to read Chrome")
                        return
                    }
                    let discoverySessions = sessions.map { ZoomMateDiscoverySession(
                        cookieHeaders: $0.cookieHeaders,
                        sourceLabel: $0.sourceLabel) }
                    let result = await ZoomMateAccountDiscoveryCoordinator.discover(
                        sessions: discoverySessions,
                        selectedAccountID: context.settings.zoomMateSelectedAccountID,
                        knownAccounts: context.settings.zoomMateKnownAccounts,
                        transport: ProviderHTTPClient.shared)
                    context.settings.zoomMateKnownAccounts = result.updatedKnownAccounts
                    if result.candidates.count == 1, context.settings.zoomMateSelectedAccountID == nil,
                       let candidate = result.candidates.first,
                       let known = result.updatedKnownAccounts?
                           .first(where: { $0.identityAliases == candidate.identityAliases })
                    {
                        let previousID: String? = nil
                        let previousEntry: CookieHeaderCache.Entry? = nil
                        let expectedNew = ZoomMateScopedCookieStore.load(forAccountID: known.id)
                        let request2 = ZoomMateAccountSelection.AdoptionRequest(
                            candidate: candidate,
                            knownAccount: known,
                            catalog: result.updatedKnownAccounts,
                            selectedAccountID: known.id,
                            previousAccountID: previousID,
                            previousExpected: previousEntry,
                            expectedNewEntry: expectedNew)
                        let outcome = await ZoomMateAccountSelection.adopt(
                            request: request2,
                            persist: { @MainActor providerConfig in
                                context.settings.updateProviderConfig(provider: .zoommate) { entry in
                                    entry.zoomMateSelectedAccountID = providerConfig.zoomMateSelectedAccountID
                                    entry.zoomMateKnownAccounts = providerConfig.zoomMateKnownAccounts
                                }
                                do {
                                    try context.settings.configStore.save(context.settings.config)
                                    return true
                                } catch {
                                    return false
                                }
                            })
                        if case .adopted = outcome {
                            context.setStatusText("zoommate-discover", nil)
                            await context.store.refreshProvider(.zoommate)
                        } else {
                            context.setStatusText("zoommate-discover", "Failed to adopt")
                        }
                        return
                    }
                    if result.candidates.isEmpty {
                        context.setStatusText("zoommate-discover", "No accounts found")
                    } else if result.selectionRequired {
                        context.setStatusText("zoommate-discover", "Select an account")
                    } else {
                        context.setStatusText("zoommate-discover", nil)
                    }
                }
            })
        return [
            ProviderSettingsActionsDescriptor(
                id: "zoommate-discover",
                title: "ZoomMate accounts",
                subtitle: "Find ZoomMate accounts signed in to Chrome.",
                actions: [discoverAction],
                isVisible: { context.settings.zoomMateCookieSource == .auto }),
        ]
    }

    @MainActor
    func settingsFields(context: ProviderSettingsContext) -> [ProviderSettingsFieldDescriptor] {
        [
            ProviderSettingsFieldDescriptor(
                id: "zoommate-cookie",
                title: "ZoomMate capture",
                subtitle: "Paste a full cURL capture from the ZoomMate AI credit usage page. " +
                    "The token expires approximately hourly, so you may need to re-paste periodically.",
                kind: .secure,
                placeholder: "curl 'https://ai.zoom.us/ai-computer/api/v1/credits/status' -H 'authorization: ...'",
                binding: context.stringBinding(\.zoomMateCookieHeader),
                actions: [
                    ProviderSettingsActionDescriptor(
                        id: "zoommate-open-app",
                        title: "Open ZoomMate",
                        style: .link,
                        isVisible: nil,
                        perform: {
                            if let url = URL(string: "https://zoommate.zoom.us/#/?settings=credit-usage") {
                                NSWorkspace.shared.open(url)
                            }
                        }),
                ],
                isVisible: { context.settings.zoomMateCookieSource == .manual },
                onActivate: nil),
        ]
    }
}
