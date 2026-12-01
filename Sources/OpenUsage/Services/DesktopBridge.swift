import Foundation
import Darwin

/// Private JSON-lines protocol for the bundled Tauri helper. Never exports auth stores or keys.
@MainActor
public final class DesktopBridge {
    /// Run the bundled helper protocol until the parent closes stdin.
    public static func serve(defaults: UserDefaults) async {
        UserDefaults.standard.setVolatileDomain(["AppleLanguages": ["en"]], forName: UserDefaults.argumentDomain)
        var bridge = await DesktopBridge(defaults: defaults)
        while let line = await Task.detached(priority: .utility, operation: { readLine() }).value {
            let data = Data(line.utf8)
            if let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               request["method"] as? String == "discover" {
                bridge = await DesktopBridge(defaults: defaults)
                FileHandle.standardOutput.write(await bridge.execute(Data(#"{"method":"refresh"}"#.utf8)))
            } else {
                FileHandle.standardOutput.write(await bridge.execute(data))
            }
            FileHandle.standardOutput.write(Data("\n".utf8))
        }
    }

    private let defaults: UserDefaults
    private var registry: WidgetRegistry
    private var runtimes: [ProviderRuntime]
    private var accounts: ProviderAccountsStore
    private var enablement: ProviderEnablementStore
    private var layout: LayoutStore
    private var snapshotCache: ProviderSnapshotCache
    private var store: WidgetDataStore
    private var observedIdentities: [String: String]
    private var loginDirectories: [String: [String]]
    private var notes: SubscriptionNotesStore
    private var seenOAuthGeneration: Int

    public init(defaults: UserDefaults) async {
        self.defaults = defaults
        self.seenOAuthGeneration = AntigravityOAuthCoordinator.shared.completedGeneration
        // Only the private bundled helper sets this callback; notify its owning shell.
        let shellPID = getppid()
        if ProcessInfo.processInfo.environment["TOKENPLAN_DESKTOP_SHELL_PID"] == String(shellPID) {
            AppNotifications.shared.onActivate = { if shellPID > 1 && getppid() == shellPID { kill(shellPID, SIGUSR1) } }
        }
        let domain = ProcessInfo.processInfo.environment["TOKENPLAN_DEFAULTS_SUITE"] ?? "com.onevalar.tokenplan"
        let fresh = SettingsMigrator.isFreshInstall(defaults: defaults, domainName: domain)
        SettingsMigrator.migrate(defaults: defaults, domainName: domain)
        LoginShellEnvironment.shared.prewarm()
        await ShellEnvironmentSnapshotStore(defaults: defaults).startRefreshTask().value
        let built = await Self.buildComponents(defaults: defaults, fresh: fresh, checkNewProviders: true)
        self.registry = built.registry
        self.runtimes = built.runtimes
        self.accounts = built.accounts
        self.enablement = built.enablement
        self.layout = built.layout
        self.snapshotCache = built.snapshotCache
        self.store = built.store
        self.observedIdentities = built.observedIdentities
        self.loginDirectories = built.loginDirectories
        self.notes = built.notes
        // An Admin key can be replaced outside the app. Verify the current organization before
        // painting a persisted API report; the cache already requires a fresh fetch on launch.
        self.store.snapshots["openai"] = nil
        self.store.snapshots["anthropic"] = nil
    }

    private struct Components {
        var registry: WidgetRegistry
        var runtimes: [ProviderRuntime]
        var accounts: ProviderAccountsStore
        var enablement: ProviderEnablementStore
        var layout: LayoutStore
        var snapshotCache: ProviderSnapshotCache
        var store: WidgetDataStore
        var observedIdentities: [String: String]
        var loginDirectories: [String: [String]]
        var notes: SubscriptionNotesStore
    }

    private static func buildComponents(defaults: UserDefaults, fresh: Bool, checkNewProviders: Bool) async -> Components {
        let assembly = await ProviderAccountAssembly.make(defaults: defaults, waitsForLoginShell: true)
        let accounts = ProviderAccountsStore(defaults: defaults)
        let enablement = ProviderEnablementStore(defaults: defaults)
        let runtimes = ProviderCatalog.make(defaults: defaults, claudeCards: assembly.claudeCards,
            codex: assembly.codex, antigravityCards: assembly.antigravityCards, claudeIdentityKeys: assembly.identityKeysByCard)
        if fresh, let seed = FirstRunSeeder.seedIfNeeded(isFreshInstall: true, providers: runtimes, enablement: enablement, onboarding: OnboardingStore(defaults: defaults)) { await seed.value }
        if checkNewProviders, let seed = NewProviderSeeder.reconcileIfNeeded(providers: runtimes, enablement: enablement) { await seed.value }
        let registry = SavedAccountProjection.retainingRecords(in: WidgetRegistry.from(runtimes), records: accounts.records)
        let expand: ([String]) -> [String] = { DefaultLayout.expandingAccounts($0, providerIDs: registry.providers.map(\.id)) }
        let layout = LayoutStore(registry: registry, pinLimit: 3, defaults: defaults,
            defaultMetricIDs: expand(DefaultLayout.metricIDs) + ["openai.month", "openai.today", "openai.tokens", "openai.requests", "anthropic.month", "anthropic.today", "anthropic.tokens", "anthropic.requests"],
            defaultPinnedMetricIDs: expand(DefaultLayout.pinnedMetricIDs),
            defaultExpandedMetricIDs: expand(DefaultLayout.expandedMetricIDs) + ["openai.today", "openai.tokens", "openai.requests", "anthropic.today", "anthropic.tokens", "anthropic.requests"],
            isProviderEnabled: { enablement.isEnabled($0) && !accounts.isRemoved($0) })
        layout.isProviderRemoved = { accounts.isRemoved($0) }
        var directories = Dictionary(uniqueKeysWithValues: assembly.claudeCards.map { ($0.id, $0.configDirectory.map { [$0] } ?? []) })
        for card in assembly.codexCards { directories[card.id] = card.authHomes }
        if assembly.codexCards.isEmpty { directories["codex"] = assembly.codex.plainAuthHomes }
        let snapshotCache = Self.makeSnapshotCache(defaults: defaults)
        let store = WidgetDataStore(registry: registry, providers: runtimes,
            cache: snapshotCache,
            defaults: defaults, isProviderEnabled: { enablement.isEnabled($0) && !accounts.isRemoved($0) },
            providerIdentityKeys: assembly.identityKeysByCard)
        return Components(registry: registry, runtimes: runtimes, accounts: accounts, enablement: enablement,
            layout: layout, snapshotCache: snapshotCache, store: store, observedIdentities: assembly.identityKeysByCard,
            loginDirectories: directories, notes: SubscriptionNotesStore(defaults: defaults))
    }

    private func reloadAccounts(refreshAccountID: String?) async {
        let previousSnapshots = store.snapshots
        let previousErrors = store.providerErrors
        let built = await Self.buildComponents(defaults: defaults, fresh: false, checkNewProviders: false)
        for (key, snap) in previousSnapshots where built.registry.provider(id: key) != nil && built.store.snapshots[key] == nil {
            built.store.snapshots[key] = snap
        }
        for (key, err) in previousErrors where built.registry.provider(id: key) != nil && key != refreshAccountID {
            built.store.providerErrors[key] = err
        }
        self.registry = built.registry; self.runtimes = built.runtimes
        self.accounts = built.accounts; self.enablement = built.enablement
        self.layout = built.layout; self.snapshotCache = built.snapshotCache
        self.store = built.store; self.observedIdentities = built.observedIdentities
        self.loginDirectories = built.loginDirectories; self.notes = built.notes
        if let refreshAccountID,
           !layout.providerOrder.isEmpty,
           !layout.providerOrder.contains(refreshAccountID),
           let lastSibling = layout.providerOrder.lastIndex(where: { ProviderAccountID.family(of: $0) == ProviderAccountID.family(of: refreshAccountID) })
        {
            layout.providerOrder.insert(refreshAccountID, at: lastSibling + 1)
            layout.persistProviderOrder()
        }
        if let refreshAccountID, built.registry.provider(id: refreshAccountID) != nil {
            _ = await store.refresh(providerID: refreshAccountID, force: true)
        }
        if refreshAccountID != "antigravity", enablement.isEnabled("antigravity"), store.snapshots["antigravity"]?.accountEmail == nil,
           built.registry.provider(id: "antigravity") != nil {
            _ = await store.refresh(providerID: "antigravity", force: true)
        }
    }

    /// The snapshot cache for this long-lived helper. The shell's own timer decides *when* to refresh (every
    /// refresh interval), so the cache here only coalesces requests that arrive almost together. Two earlier
    /// settings made refreshes silently do nothing, which showed "refreshed" while the numbers stayed old:
    /// - a freshness window as long as the refresh interval meant a timer tick landing a moment early, or any
    ///   tick after a manual refresh, found a "fresh" snapshot and skipped the fetch (so data was refreshed
    ///   only every *second* interval);
    /// - treating a snapshot persisted by the previous session as fresh meant that after a relaunch nothing was
    ///   fetched until the old interval ran out. (That mode exists for the one-shot command-line tool.)
    static let coalescingWindow: TimeInterval = 20

    static func makeSnapshotCache(defaults: UserDefaults, now: @escaping () -> Date = Date.init) -> ProviderSnapshotCache {
        ProviderSnapshotCache(userDefaults: defaults, ttl: coalescingWindow, allowsPersistedFreshness: false, now: now)
    }

    /// A press of Refresh sends `force: true` and must fetch from every provider; the shell's timer and the
    /// launch refresh omit it and are allowed to reuse a snapshot fetched moments ago.
    static func isForcedRefresh(_ request: [String: Any]) -> Bool {
        request["force"] as? Bool ?? false
    }

    public func execute(_ input: Data) async -> Data {
        do {
            guard input.count <= 65536,
                  let request = try JSONSerialization.jsonObject(with: input) as? [String: Any],
                  let method = request["method"] as? String else { throw Failure.invalid }
            if AntigravityOAuthCoordinator.shared.completedGeneration != seenOAuthGeneration {
                seenOAuthGeneration = AntigravityOAuthCoordinator.shared.completedGeneration
                await reloadAccounts(refreshAccountID: AntigravityOAuthCoordinator.shared.lastCompletedAccountID)
            }
            let id = request["accountId"] as? String ?? ""
            let value = request["value"]
            if !["state", "refresh", "settings", "notificationPermission", "notify", "oauthStart", "oauthPoll", "oauthCancel"].contains(method) {
                guard (registry.provider(id: id) != nil || accounts.records.contains { $0.id == id }), !accounts.isRemoved(id) else { throw Failure.invalid }
            }
            var extraFields: [String: Any] = [:]
            switch method {
            case "state": break
            case "oauthStart":
                let targetID = id.isEmpty ? "antigravity" : id
                guard ProviderAccountID.family(of: targetID) == "antigravity" else { throw Failure.invalid }
                var expectedGoogleID: String?
                if !id.isEmpty, let record = accounts.records.first(where: { $0.id == id && $0.family == "antigravity" && !$0.removedTombstone }) {
                    expectedGoogleID = record.identityKey
                } else if id.contains("@") {
                    throw Failure.invalid
                }
                let label = (value as? String) ?? ""
                guard label.count <= 120, !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw Failure.invalid }
                let started = try AntigravityOAuthCoordinator.shared.start(
                    label: label,
                    expectedGoogleID: expectedGoogleID,
                    defaults: defaults
                )
                extraFields["authUrl"] = started.authURL
                extraFields["sessionId"] = started.sessionID
            case "oauthPoll":
                guard let sessionID = value as? String, !sessionID.isEmpty, sessionID.count <= 128 else { throw Failure.invalid }
                switch AntigravityOAuthCoordinator.shared.poll(sessionID: sessionID) {
                case .pending:
                    extraFields["oauthStatus"] = "pending"
                case .completed(let accountID, _):
                    extraFields["oauthStatus"] = "completed"
                    extraFields["accountId"] = accountID
                case .failed(let message):
                    extraFields["oauthStatus"] = "failed"
                    extraFields["oauthError"] = message
                }
            case "oauthCancel":
                if let sessionID = value as? String, sessionID.count <= 128 {
                    AntigravityOAuthCoordinator.shared.cancel(sessionID: sessionID)
                }
            case "notificationPermission":
                AppNotifications.shared.registerAsDelegate()
                let status = await AppNotifications.shared.authorizationStatus()
                if status == .denied { throw Failure.notification }
                if ![.authorized, .provisional].contains(status) {
                    guard await AppNotifications.shared.requestAuthorization().value else { throw Failure.notification }
                }
            case "notify":
                guard let fields = value as? [String: String],
                      let title = fields["title"], let body = fields["body"],
                      title.count < 500, body.count < 2000 else { throw Failure.invalid }
                AppNotifications.shared.registerAsDelegate()
                guard await AppNotifications.shared.post(idPrefix: "desktop", title: title, subtitle: "", body: body) else { throw Failure.notification }
            case "refresh":
                let force = Self.isForcedRefresh(request)
                if id.isEmpty { await store.refreshAll(force: force) }
                else {
                    guard enablement.isEnabled(id), !accounts.isRemoved(id) else { throw Failure.invalid }
                    if accounts.records.contains(where: { $0.id == id && observedIdentities[id] != $0.identityKey }) { break }
                    guard registry.provider(id: id) != nil else { throw Failure.invalid }
                    _ = await store.refresh(providerID: id, force: force)
                }
                await PersistentJSONLScanCaches.flushPendingWrites()
            case "enabled":
                guard let enabled = value as? Bool else { throw Failure.invalid }
                var added = Set(defaults.stringArray(forKey: "tokenplan.desktop.addedAccounts") ?? [])
                if enabled || enablement.isEnabled(id) { added.insert(id) }
                defaults.set(Array(added), forKey: "tokenplan.desktop.addedAccounts")
                enablement.setEnabled(enabled, for: id)
            case "remove":
                if let record = accounts.records.first(where: { $0.id == id }) {
                    if record.family == "antigravity" {
                        let googleID = record.identityKey
                        await loadOffMainActor { AntigravitySavedAccountsStore().removeAccount(googleID: googleID) }
                    }
                    accounts.remove(id)
                }
                enablement.setEnabled(false, for: id)
                defaults.set((defaults.stringArray(forKey: "tokenplan.desktop.addedAccounts") ?? []).filter { $0 != id }, forKey: "tokenplan.desktop.addedAccounts")
            case "tray":
                guard let enabled = value as? Bool else { throw Failure.invalid }
                layout.setMenuBarEntrySelected(enabled, for: id)
            case "note":
                guard let note = value as? String, note.count <= 2000 else { throw Failure.invalid }
                notes.setNote(note, for: id)
            case "move":
                guard let offset = value as? Int, abs(offset) == 1 else { throw Failure.invalid }
                var order = accountIDs()
                guard let index = order.firstIndex(of: id), order.indices.contains(index + offset) else { break }
                order.swapAt(index, index + offset); layout.providerOrder = order; layout.persistProviderOrder()
            case "metricLayout":
                try DesktopMetricLayout.apply(value, accountID: id, registry: registry, layout: layout)
            case "metric":
                guard let metricID = request["metricId"] as? String,
                      registry.descriptor(id: metricID)?.providerID == id,
                      let options = value as? [String: Any] else { throw Failure.invalid }
                if let placement = options["placement"] as? String {
                    guard ["home", "details", "hidden"].contains(placement) else { throw Failure.invalid }
                    layout.setMetricEnabled(metricID, placement != "hidden")
                    if placement == "details" { layout.expandedMetricIDs.insert(metricID) }
                    else { layout.expandedMetricIDs.remove(metricID) }
                    layout.persistExpanded()
                }
                if let pinned = options["pinned"] as? Bool {
                    guard !pinned || layout.canPin(metricID) || layout.isPinned(metricID) else { throw Failure.pinLimit }
                    layout.setPinned(pinned, for: metricID)
                }
            case "key":
                guard let provider = runtimes.first(where: { $0.provider.id == id }) as? any APIKeyManaging,
                      let key = value as? String, key.utf8.count <= 8192 else { throw Failure.invalid }
                if key.isEmpty { try provider.deleteAPIKey() } else { try provider.saveAPIKey(key) }
                if ["openai", "anthropic"].contains(id), let runtime = runtimes.first(where: { $0.provider.id == id }) {
                    // A replacement Admin key can belong to a different organization.
                    snapshotCache.store(.make(provider: runtime.provider, plan: nil, lines: [], refreshedAt: Date()))
                    store.snapshots[id] = nil
                    store.clearFailureBackoff(for: id)
                    if !key.isEmpty { await store.refresh(providerID: id, force: true) }
                }
            case "settings":
                guard let settings = value as? [String: Any] else { throw Failure.invalid }
                let trayStyle = try settings["trayStyle"].map { try DesktopTrayStyle(validating: $0) }
                if let flags = settings["notifications"] as? [Bool], flags.count == 3 {
                    for (key, flag) in zip(["underTenPercent", "healthyToClose", "closeToRunningOut"], flags) { defaults.set(flag, forKey: "tokenplan.notifications.\(key)") }
                }
                if let shortcut = settings["shortcut"] as? String, shortcut.count <= 100 { defaults.set(shortcut, forKey: "tokenplan.desktop.shortcut") }
                if let remaining = settings["showRemaining"] as? Bool { store.meterStyle = remaining ? .remaining : .used }
                if let position = settings["ringIconPosition"] as? String {
                    guard ["inside", "left"].contains(position) else { throw Failure.invalid }
                    defaults.set(position, forKey: "tokenplan.desktop.ringIconPosition")
                }
                if let language = settings["language"] as? String {
                    guard LanguageSetting(rawValue: language) != nil else { throw Failure.invalid }
                    defaults.set(language, forKey: LanguageSetting.key)
                }
                if let appearance = settings["appearance"] as? String {
                    guard AppearanceSetting(rawValue: appearance) != nil else { throw Failure.invalid }
                    defaults.set(appearance, forKey: AppearanceSetting.key)
                }
                if let minutes = settings["refreshMinutes"] as? Int {
                    guard RefreshSetting.options.contains(minutes) else { throw Failure.invalid }
                    RefreshSetting.setMinutes(minutes, defaults: defaults)
                }
                if let automatic = settings["autoUpdates"] as? Bool { defaults.set(automatic, forKey: "SUAutomaticallyCheckForUpdates") }
                if let automatic = settings["autoRefresh"] as? Bool { defaults.set(automatic, forKey: "tokenplan.desktop.autoRefresh") }
                trayStyle?.save(defaults: defaults)
            default: throw Failure.invalid
            }
            var reply: [String: Any] = ["ok": true, "state": try snapshot()]
            for (k, v) in extraFields { reply[k] = v }
            return try JSONSerialization.data(withJSONObject: reply)
        } catch {
            AppLog.warn(.config, "Desktop bridge request failed: \(type(of: error))")
            let code = (error as? Failure) == .pinLimit ? "pin_limit" : (error as? Failure) == .notification ? "notification_failed" : "request_failed"
            return (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": code])) ?? Data()
        }
    }

    private enum Failure: Error { case invalid, pinLimit, notification }

    private func accountIDs() -> [String] {
        SavedAccountProjection.orderedIDs(runtimeIDs: registry.orderedProviderIDs(savedOrder: layout.providerOrder),
            records: accounts.records, order: layout.providerOrder)
    }

    private func apiKeyStatus(for id: String) -> String {
        guard let provider = runtimes.first(where: { $0.provider.id == id }) as? any APIKeyManaging else { return "notSet" }
        switch provider.apiKeyStatus {
        case .notSet: return "notSet"
        case .fromEnvironment: return "fromEnvironment"
        case .saved: return "saved"
        case .overrideActive: return "overrideActive"
        }
    }

    private func snapshot() throws -> [String: Any] {
        let trayStyle = try DesktopTrayStyle.read(defaults: defaults, legacyStyle: layout.menuBarStyle)
        let entries: [[String: Any]] = accountIDs().compactMap { id in
            if let record = accounts.records.first(where: { $0.id == id }), !record.removedTombstone,
               observedIdentities[id] != record.identityKey {
                return SavedAccountProjection.placeholder(record: record, enabled: enablement.isEnabled(id),
                    tray: layout.isMenuBarAccountVisible(id) && layout.isMenuBarServiceVisible(id), note: notes.note(for: id), differentAccount: observedIdentities.contains { ProviderAccountID.family(of: $0.key) == record.family && $0.value != record.identityKey })
            }
            guard let provider = registry.provider(id: id), !accounts.isRemoved(id) else { return nil }
            let snapshot = store.snapshots[id]
            let history = snapshot?.usageHistory?.series.daily.map { entry in
                ["date": entry.date, "tokens": entry.totalTokens, "cost": entry.costUSD as Any? ?? NSNull(),
                 "models": (snapshot?.usageHistory?.modelUsage?.daily.first { day in day.date == entry.date }?.models ?? []).map { model in
                     ["model": model.model, "tokens": model.totalTokens, "cost": model.costUSD as Any? ?? NSNull(),
                      "variants": (model.variants ?? []).map { ["model": $0.model, "tokens": $0.totalTokens, "cost": $0.costUSD as Any? ?? NSNull()] as [String: Any] }] as [String: Any]
                 }] as [String: Any]
            } ?? []
            let metrics = layout.orderedSupportedMetrics(for: id).map { descriptor -> [String: Any] in
                let data = store.data(for: descriptor)
                var metric: [String: Any] = [
                    "id": descriptor.id, "label": descriptor.metricLabel,
                    "placement": !layout.isMetricEnabled(descriptor.id) ? "hidden" : layout.expandedMetricIDs.contains(descriptor.id) ? "details" : "home",
                    "pinned": layout.isPinned(descriptor.id), "pinnable": descriptor.pinnable,
                    "hasData": data.hasData, "unit": data.kind.rawValue,
                    "statusText": data.valueTextOverride ?? "",
                    "percent": NSNull(), "amount": NSNull(), "resetsAt": NSNull(), "periodSeconds": NSNull(),
                    "notStarted": data.hasData && data.isFreshSessionWindow(),
                    "expiries": data.expiriesAt.map { OpenUsageISO8601.string(from: $0) },
                    "chart": data.chartPoints.map { ["label": $0.label, "value": $0.value] as [String: Any] },
                    "values": data.selectedValues.map { ["amount": $0.number, "unit": $0.kind.rawValue, "label": $0.label ?? ""] as [String: Any] }
                ]
                if data.hasData && data.valueTextOverride == nil {
                    if let limit = data.limit, limit > 0 { metric["percent"] = data.displayedValue / limit * 100 }
                    else { metric["amount"] = data.used }
                    metric["resetsAt"] = data.resetsAt.map { OpenUsageISO8601.string(from: $0) } as Any? ?? NSNull()
                    metric["periodSeconds"] = data.periodDurationMs.map { Double($0) / 1000 } as Any? ?? NSNull()
                }
                return metric
            }
            return [
                "id": id, "family": ProviderAccountID.family(of: id),
                "name": ProviderAccountID.family(of: id) == "claude" ? "Claude" : ProviderAccountID.family(of: id) == "codex" ? "Codex" : ProviderAccountID.family(of: id) == "antigravity" ? "Antigravity" : provider.displayName,
                "email": snapshot?.accountEmail ?? store.accountLabel(for: provider) ?? "",
                "plan": snapshot?.plan ?? "", "enabled": enablement.isEnabled(id),
                "tray": layout.isMenuBarAccountVisible(id) && layout.isMenuBarServiceVisible(id),
                "removable": accounts.records.contains { $0.id == id }, "apiKey": runtimes.first { $0.provider.id == id } is any APIKeyManaging,
                "apiKeyStatus": apiKeyStatus(for: id),
                "loginDirectories": loginDirectories[id] ?? [],
                "connection": observedIdentities[id] == nil ? "unchecked" : "available",
                "note": notes.note(for: id), "metrics": metrics, "history": history,
                "historyScope": ProviderAccountID.family(of: id) == "antigravity" ? "device" : "account", "historyPartial": !(snapshot?.usageHistory?.unknownModelsByDay.isEmpty ?? true),
                "error": store.errorMessage(for: id) ?? "", "warning": store.warningMessage(for: id) ?? "",
                "fetchedAt": snapshot.map { OpenUsageISO8601.string(from: $0.refreshedAt) } ?? ""
            ]
        }
        let added = Set(defaults.stringArray(forKey: "tokenplan.desktop.addedAccounts") ?? [])
        let managedEntries = entries.map { entry in
            var entry = entry
            entry["added"] = (entry["enabled"] as? Bool == true) || added.contains(entry["id"] as? String ?? "")
            return entry
        }
        return ["schema": "tokenplan.desktop.v1", "accounts": managedEntries, "settings": [
            "showRemaining": store.meterStyle == .remaining,
            "notifications": ["underTenPercent", "healthyToClose", "closeToRunningOut"].map { defaults.bool(forKey: "tokenplan.notifications.\($0)") },
            "shortcut": DesktopShortcutMigration.read(defaults: defaults),
            "locale": Locale.current.identifier,
            "appearance": defaults.string(forKey: AppearanceSetting.key) ?? "system",
            "language": defaults.string(forKey: LanguageSetting.key) ?? "system",
            "trayStyle": trayStyle,
            "ringIconPosition": defaults.string(forKey: "tokenplan.desktop.ringIconPosition") == "left" ? "left" : "inside",
            "refreshMinutes": RefreshSetting.minutes(defaults: defaults),
            "autoUpdates": defaults.object(forKey: "SUAutomaticallyCheckForUpdates") as? Bool ?? true,
            "autoRefresh": defaults.object(forKey: "tokenplan.desktop.autoRefresh") as? Bool ?? true
        ]]
    }
}
