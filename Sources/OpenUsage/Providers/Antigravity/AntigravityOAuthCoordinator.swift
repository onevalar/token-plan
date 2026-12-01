import CryptoKit
import Darwin
import Foundation

@MainActor
final class AntigravityOAuthCoordinator {
    static let shared = AntigravityOAuthCoordinator()

    enum SessionStatus: Equatable, Sendable {
        case pending
        case completed(accountID: String, email: String)
        case failed(message: String)
    }

    struct StartOutcome: Equatable, Sendable {
        var sessionID: String
        var authURL: String
    }

    private struct ActiveSession {
        var id: String
        var task: Task<Void, Never>
        var closeListener: @Sendable () -> Void
        var status: SessionStatus
    }

    private var active: ActiveSession?
    private(set) var completedGeneration: Int = 0
    private(set) var lastCompletedAccountID: String?

    var usageClient: AntigravityUsageClient
    var authStore: AntigravityAuthStore
    var savedStore: AntigravitySavedAccountsStore

    init(
        usageClient: AntigravityUsageClient = AntigravityUsageClient(),
        authStore: AntigravityAuthStore = AntigravityAuthStore(),
        savedStore: AntigravitySavedAccountsStore = AntigravitySavedAccountsStore()
    ) {
        self.usageClient = usageClient
        self.authStore = authStore
        self.savedStore = savedStore
    }

    func start(
        label: String,
        expectedGoogleID: String?,
        defaults: UserDefaults
    ) throws -> StartOutcome {
        cancelCurrent()

        let listener = try LoopbackCallbackListener()
        let sessionID = UUID().uuidString.lowercased()
        let state = Self.randomHex(byteCount: 16)
        let codeVerifier = Self.randomBase64URL(byteCount: 32)
        let codeChallenge = Self.sha256Base64URL(codeVerifier)
        let redirectURI = "http://127.0.0.1:\(listener.port)/auth/callback"
        let authURL = Self.buildAuthorizationURL(
            redirectURI: redirectURI,
            state: state,
            codeChallenge: codeChallenge
        )
        let trimmedLabel = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))

        let task = Task { @MainActor [weak self] in
            let callbackResult = await Task.detached(priority: .userInitiated) {
                listener.acceptCallback(expectedState: state, timeoutSeconds: 300)
            }.value
            guard let self, !Task.isCancelled, self.active?.id == sessionID else { return }
            await self.finishCallback(
                callbackResult,
                sessionID: sessionID,
                redirectURI: redirectURI,
                codeVerifier: codeVerifier,
                label: trimmedLabel,
                expectedGoogleID: expectedGoogleID,
                defaults: defaults
            )
        }

        active = ActiveSession(
            id: sessionID,
            task: task,
            closeListener: { listener.close() },
            status: .pending
        )
        return StartOutcome(sessionID: sessionID, authURL: authURL)
    }

    func poll(sessionID: String) -> SessionStatus {
        guard let active, active.id == sessionID else {
            return .failed(message: "Sign-in session expired. Start sign-in again.")
        }
        return active.status
    }

    func cancel(sessionID: String) {
        guard let active, active.id == sessionID else { return }
        cancelCurrent()
    }

    func cancelCurrent() {
        guard let current = active else { return }
        active = nil
        current.closeListener()
        current.task.cancel()
    }

    private func finishCallback(
        _ outcome: CallbackResult,
        sessionID: String,
        redirectURI: String,
        codeVerifier: String,
        label: String,
        expectedGoogleID: String?,
        defaults: UserDefaults
    ) async {
        guard active?.id == sessionID else { return }
        switch outcome {
        case .cancelled:
            setStatus(sessionID: sessionID, .failed(message: "Sign-in was canceled or timed out."))
        case .denied:
            setStatus(sessionID: sessionID, .failed(message: "Google sign-in was canceled in the browser."))
        case .invalid:
            setStatus(sessionID: sessionID, .failed(message: "Could not verify the browser sign-in callback. Try again."))
        case .code(let code):
            let exchanged = await usageClient.exchangeAuthorizationCode(
                code,
                redirectURI: redirectURI,
                codeVerifier: codeVerifier
            )
            guard active?.id == sessionID else { return }
            let accessToken: String
            let refreshToken: String?
            let expiresIn: Double
            switch exchanged {
            case .exchanged(let access, let refresh, let ttl):
                accessToken = access
                refreshToken = refresh
                expiresIn = ttl
            case .authFailed:
                setStatus(sessionID: sessionID, .failed(message: "Google authorization expired before completion. Sign in again."))
                return
            case .unavailable:
                setStatus(sessionID: sessionID, .failed(message: "Could not reach Google to finish signing in. Check your network and try again."))
                return
            }

            let userInfo = await usageClient.fetchUserInfo(token: accessToken)
            guard active?.id == sessionID else { return }
            let identity: AntigravityAccountIdentity
            switch userInfo {
            case .ok(let resolved):
                identity = resolved.normalized
            case .authFailed, .unavailable:
                setStatus(sessionID: sessionID, .failed(message: "Signed in, but could not verify the Google account address. Try again."))
                return
            }

            if let expectedGoogleID, identity.googleID != expectedGoogleID {
                setStatus(sessionID: sessionID, .failed(message: "Signed in to a different Google account. Choose the matching Google account and try again."))
                return
            }

            let savedStore = self.savedStore
            let existingRefresh = await loadOffMainActor {
                savedStore.loadAccount(googleID: identity.googleID)?.refreshToken
            }
            guard let finalRefresh = refreshToken ?? existingRefresh else {
                setStatus(sessionID: sessionID, .failed(message: "Google did not return a refresh credential. Sign in again and grant offline access."))
                return
            }

            do {
                let cardID = try await persistAuthorizedAccount(
                    identity: identity,
                    accessToken: accessToken,
                    refreshToken: finalRefresh,
                    expiresIn: expiresIn,
                    label: label,
                    defaults: defaults
                )
                guard active?.id == sessionID else { return }
                completedGeneration += 1
                lastCompletedAccountID = cardID
                setStatus(sessionID: sessionID, .completed(accountID: cardID, email: identity.email))
            } catch {
                setStatus(sessionID: sessionID, .failed(message: "Could not save the new Google account locally. Check disk permissions and try again."))
            }
        }
    }

    func persistAuthorizedAccount(
        identity: AntigravityAccountIdentity,
        accessToken: String,
        refreshToken: String,
        expiresIn: Double,
        label: String,
        defaults: UserDefaults
    ) async throws -> String {
        let authStore = self.authStore
        let savedStore = self.savedStore
        let usageClient = self.usageClient

        let keychainIdentity = await ProviderAccountAssembly.resolveAntigravityKeychainIdentity(
            authStore: authStore,
            savedStore: savedStore,
            usageClient: usageClient
        )

        AntigravitySavedAccountsStore.clearTombstoneIfPresent(googleID: identity.googleID, defaults: defaults)

        let expiresAtMs = (savedStore.now().timeIntervalSince1970 + expiresIn) * 1000
        try await loadOffMainActor {
            try savedStore.upsertAccount(
                identity: identity,
                refreshToken: refreshToken,
                accessToken: accessToken,
                expiresAtMs: expiresAtMs
            )
        }

        let accountsStore = ProviderAccountsStore(defaults: defaults)
        var observations: [ProviderAccountsStore.AccountObservation] = []
        if let keychainIdentity {
            observations.append(.init(
                family: "antigravity",
                identityKey: keychainIdentity.googleID,
                label: keychainIdentity.email,
                sources: [ProviderAccountSource(kind: .defaultHome, anchor: savedStore.accountsPath, holdsDefaultSource: true)]
            ))
        }
        if keychainIdentity?.googleID != identity.googleID {
            observations.append(.init(
                family: "antigravity",
                identityKey: identity.googleID,
                label: identity.email,
                sources: [ProviderAccountSource(kind: .defaultHome, anchor: savedStore.accountsPath, holdsDefaultSource: keychainIdentity == nil)]
            ))
        }
        let records = accountsStore.reconcile(with: observations)
        guard let record = records.first(where: { $0.family == "antigravity" && $0.identityKey == identity.googleID && !$0.removedTombstone }) else {
            throw AntigravityError.invalidCredentialData
        }

        let enablement = ProviderEnablementStore(defaults: defaults)
        enablement.setEnabled(true, for: record.id)
        var added = Set(defaults.stringArray(forKey: "tokenplan.desktop.addedAccounts") ?? [])
        added.insert(record.id)
        if let primaryRecord = records.first(where: { $0.family == "antigravity" && $0.id == "antigravity" && !$0.removedTombstone }),
           enablement.isEnabled(primaryRecord.id) {
            added.insert(primaryRecord.id)
        }
        defaults.set(Array(added), forKey: "tokenplan.desktop.addedAccounts")

        if !label.isEmpty {
            let notes = SubscriptionNotesStore(defaults: defaults)
            if notes.note(for: record.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                notes.setNote(label, for: record.id)
            }
        }
        return record.id
    }

    private func setStatus(sessionID: String, _ status: SessionStatus) {
        guard var current = active, current.id == sessionID else { return }
        current.status = status
        active = current
    }

    static func buildAuthorizationURL(redirectURI: String, state: String, codeChallenge: String) -> String {
        let scope = AntigravityUsageClient.oauthScopes.joined(separator: " ")
        let query = [
            "client_id=\(AntigravityUsageClient.googleClientID.urlFormEncoded)",
            "redirect_uri=\(redirectURI.urlFormEncoded)",
            "response_type=code",
            "scope=\(scope.urlFormEncoded)",
            "access_type=offline",
            "prompt=\("select_account consent".urlFormEncoded)",
            "state=\(state.urlFormEncoded)",
            "code_challenge=\(codeChallenge.urlFormEncoded)",
            "code_challenge_method=S256"
        ].joined(separator: "&")
        return "\(AntigravityUsageClient.googleAuthURL)?\(query)"
    }

    static func randomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    static func sha256Base64URL(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private enum CallbackResult: Sendable {
    case code(String)
    case denied
    case invalid
    case cancelled
}

private final class LoopbackCallbackListener: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    let port: UInt16

    init() throws {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        var reuse: Int32 = 1
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(sock, 4) == 0 else {
            _ = Darwin.close(sock)
            throw POSIXError(.EADDRINUSE)
        }

        var assigned = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &assigned) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(sock, $0, &len)
            }
        }
        guard named == 0 else {
            _ = Darwin.close(sock)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        self.fd = sock
        self.port = UInt16(bigEndian: assigned.sin_port)
    }

    func close() {
        lock.lock()
        let current = fd
        fd = -1
        lock.unlock()
        if current >= 0 {
            _ = Darwin.shutdown(current, SHUT_RDWR)
            _ = Darwin.close(current)
        }
    }

    private func currentFD() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return fd
    }

    func acceptCallback(expectedState: String, timeoutSeconds: TimeInterval) -> CallbackResult {
        defer { close() }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let sock = currentFD()
            if sock < 0 { return .cancelled }

            var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 250)
            if ready < 0 {
                if errno == EINTR { continue }
                return .cancelled
            }
            if ready == 0 { continue }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(sock, $0, &clientLen)
                }
            }
            if client < 0 {
                if currentFD() < 0 { return .cancelled }
                continue
            }

            if let result = handleClient(client, expectedState: expectedState) {
                return result
            }
        }
        return .cancelled
    }

    private func handleClient(_ client: Int32, expectedState: String) -> CallbackResult? {
        defer { _ = Darwin.close(client) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = Darwin.setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: 8192)
        let count = Darwin.recv(client, &buffer, buffer.count, 0)
        guard count > 0 else { return nil }
        let requestText = String(decoding: buffer.prefix(count), as: UTF8.self)
        guard let firstLine = requestText.components(separatedBy: "\r\n").first,
              let target = firstLine.split(separator: " ").dropFirst().first,
              let components = URLComponents(string: "http://127.0.0.1\(target)")
        else {
            Self.writeHTTP(client, status: "400 Bad Request", body: "Invalid callback request.")
            return .invalid
        }

        if components.path != "/auth/callback" {
            Self.writeHTTP(client, status: "404 Not Found", body: "Not found.")
            return nil
        }

        let items = components.queryItems ?? []
        let state = items.first(where: { $0.name == "state" })?.value
        guard state == expectedState else {
            Self.writeHTTP(client, status: "400 Bad Request", body: Self.htmlPage(
                title: "Sign-In Could Not Be Verified",
                detail: "Please return to TokenPlan and start sign-in again."
            ))
            return .invalid
        }

        if items.first(where: { $0.name == "error" })?.value != nil {
            Self.writeHTTP(client, status: "200 OK", body: Self.htmlPage(
                title: "Sign-In Canceled",
                detail: "You can close this tab and return to TokenPlan."
            ))
            return .denied
        }

        guard let code = items.first(where: { $0.name == "code" })?.value?.nilIfEmpty else {
            Self.writeHTTP(client, status: "400 Bad Request", body: Self.htmlPage(
                title: "Missing Authorization Code",
                detail: "Please return to TokenPlan and try signing in again."
            ))
            return .invalid
        }

        Self.writeHTTP(client, status: "200 OK", body: Self.htmlPage(
            title: "Google Account Connected",
            detail: "Authorization is complete. You can close this tab and return to TokenPlan."
        ))
        return .code(code)
    }

    private static func writeHTTP(_ client: Int32, status: String, body: String) {
        let payload = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(payload.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(payload)
        response.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(client, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private static func htmlPage(title: String, detail: String) -> String {
        """
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>TokenPlan</title><style>body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0;background:#fafafa;color:#18181b}@media(prefers-color-scheme:dark){body{background:#141416;color:#f4f4f5}}.card{max-width:400px;padding:28px 32px;border-radius:14px;border:1px solid rgba(128,128,128,.2);text-align:center}h1{font-size:18px;margin:0 0 8px}p{font-size:14px;opacity:.75;margin:0;line-height:1.5}</style></head><body><div class="card"><h1>\(title)</h1><p>\(detail)</p></div></body></html>
        """
    }
}
