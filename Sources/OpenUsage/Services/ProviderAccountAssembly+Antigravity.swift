import Foundation

struct AntigravityAccountCard: Equatable, Sendable {
    let id: String
    let identity: AntigravityAccountIdentity
    let displayName: String
}

extension ProviderAccountAssembly {
    static func makeAntigravityCards(
        observer: DefaultAccountObserver,
        accountsStore: ProviderAccountsStore,
        savedStore: AntigravitySavedAccountsStore? = nil,
        usageClient: AntigravityUsageClient = AntigravityUsageClient()
    ) async -> [AntigravityAccountCard] {
        let store = savedStore ?? AntigravitySavedAccountsStore(files: observer.files)
        let authStore = AntigravityAuthStore(keychain: observer.keychain, files: observer.files)
        let savedAccounts = await loadOffMainActor { store.loadAccounts() }
        let hasEstablishedRecords = accountsStore.records.contains {
            $0.family == "antigravity" && !$0.removedTombstone
        }
        guard !savedAccounts.isEmpty || hasEstablishedRecords else {
            return []
        }

        let keychainIdentity = await resolveAntigravityKeychainIdentity(
            authStore: authStore,
            savedStore: store,
            usageClient: usageClient
        )

        var observations: [ProviderAccountsStore.AccountObservation] = []
        var identitiesByID: [String: AntigravityAccountIdentity] = [:]

        if let keychainIdentity {
            identitiesByID[keychainIdentity.googleID] = keychainIdentity
            observations.append(.init(
                family: "antigravity",
                identityKey: keychainIdentity.googleID,
                label: keychainIdentity.email,
                sources: [ProviderAccountSource(kind: .defaultHome, anchor: store.accountsPath, holdsDefaultSource: true)]
            ))
        }

        for account in savedAccounts {
            let identity = AntigravityAccountIdentity(googleID: account.googleID, email: account.email).normalized
            identitiesByID[identity.googleID] = identity
            if let existingIndex = observations.firstIndex(where: { $0.identityKey == identity.googleID }) {
                if observations[existingIndex].label?.nilIfEmpty == nil {
                    observations[existingIndex].label = identity.email
                }
            } else {
                observations.append(.init(
                    family: "antigravity",
                    identityKey: identity.googleID,
                    label: identity.email,
                    sources: [ProviderAccountSource(kind: .defaultHome, anchor: store.accountsPath, holdsDefaultSource: false)]
                ))
            }
        }

        let records = accountsStore.reconcile(with: observations)
        return records.compactMap { record -> AntigravityAccountCard? in
            guard record.family == "antigravity",
                  !record.removedTombstone,
                  let identity = identitiesByID[record.identityKey]
            else { return nil }
            return AntigravityAccountCard(
                id: record.id,
                identity: identity,
                displayName: "Antigravity"
            )
        }
    }

    /// Resolves and backs up the active Keychain Antigravity login so the primary account retains the
    /// bare `antigravity` card ID and stays readable even after the user switches accounts in the IDE.
    static func resolveAntigravityKeychainIdentity(
        authStore: AntigravityAuthStore,
        savedStore: AntigravitySavedAccountsStore,
        usageClient: AntigravityUsageClient
    ) async -> AntigravityAccountIdentity? {
        guard let keychainToken = try? await loadOffMainActor({ try authStore.loadKeychainToken() }) else {
            return nil
        }
        if let cached = await loadOffMainActor({ savedStore.loadCachedKeychainIdentity(matching: keychainToken) }) {
            if let refresh = keychainToken.refreshToken?.nilIfEmpty,
               await loadOffMainActor({ savedStore.loadAccount(googleID: cached.googleID) }) == nil
            {
                let expiryMs = keychainToken.expiry.map { $0.timeIntervalSince1970 * 1000 }
                await loadOffMainActor {
                    try? savedStore.upsertAccount(
                        identity: cached,
                        refreshToken: refresh,
                        accessToken: keychainToken.accessToken,
                        expiresAtMs: expiryMs
                    )
                }
            }
            return cached
        }

        var candidateAccess: String?
        var refreshedExpiresIn: Double?
        if let access = keychainToken.accessToken?.nilIfEmpty, authStore.isUsable(expiry: keychainToken.expiry) {
            candidateAccess = access
        } else if let cachedAccess = await loadOffMainActor({ authStore.loadCachedToken(matching: keychainToken) }) {
            candidateAccess = cachedAccess
        }

        if let access = candidateAccess, case .ok(let identity) = await usageClient.fetchUserInfo(token: access) {
            await persistResolvedKeychainIdentity(
                identity,
                keychainToken: keychainToken,
                accessToken: access,
                expiresIn: nil,
                savedStore: savedStore
            )
            return identity
        }

        guard let refreshToken = keychainToken.refreshToken?.nilIfEmpty,
              case .refreshed(let freshAccess, let expiresIn) = await usageClient.refreshGoogleToken(refreshToken)
        else {
            return nil
        }
        refreshedExpiresIn = expiresIn
        await loadOffMainActor {
            authStore.cacheToken(freshAccess, expiresIn: expiresIn, sourceRefreshToken: refreshToken)
        }
        guard case .ok(let identity) = await usageClient.fetchUserInfo(token: freshAccess) else {
            return nil
        }
        await persistResolvedKeychainIdentity(
            identity,
            keychainToken: keychainToken,
            accessToken: freshAccess,
            expiresIn: refreshedExpiresIn,
            savedStore: savedStore
        )
        return identity
    }

    private static func persistResolvedKeychainIdentity(
        _ identity: AntigravityAccountIdentity,
        keychainToken: AntigravityKeychainToken,
        accessToken: String?,
        expiresIn: Double?,
        savedStore: AntigravitySavedAccountsStore
    ) async {
        let nowDate = savedStore.now()
        await loadOffMainActor {
            savedStore.cacheKeychainIdentity(identity, matching: keychainToken)
            if let refresh = keychainToken.refreshToken?.nilIfEmpty {
                let expiryMs = expiresIn.map { (nowDate.timeIntervalSince1970 + $0) * 1000 }
                    ?? keychainToken.expiry.map { $0.timeIntervalSince1970 * 1000 }
                try? savedStore.upsertAccount(
                    identity: identity,
                    refreshToken: refresh,
                    accessToken: accessToken,
                    expiresAtMs: expiryMs
                )
            }
        }
    }
}
