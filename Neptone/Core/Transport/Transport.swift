import Foundation

/// The app's only way to the NeptoneD server.
///
/// It owns the device credential and the TLS engine. Requests from the app go to the engine's
/// loopback proxy (`http://127.0.0.1:<port>`, authorized by a per-launch secret), which
/// forwards them over NeptoneD's strict mutual-TLS profile: TLS 1.3, X25519MLKEM768 and
/// ML-DSA-65 only, the server pinned to the root saved at enrollment. Nothing ever falls back
/// to a weaker connection; failures surface as `TransportError`.
///
/// Lifecycle: `start()` on launch (or lazily on first use), `sceneWillEnterForeground()` checks
/// the proxy and restarts it if iOS tore its socket down. The port and secret are kept across
/// restarts, so capability URLs stay valid for the life of the process.
actor Transport {
    enum Event: Hashable, Sendable {
        /// The server revoked this device (`device_denied`).
        case deviceDenied
        /// The certificate expired; the device must enroll again.
        case credentialExpired
        case accountDisabled
        /// A renewed certificate is in use.
        case renewed(notAfter: Date)
        /// An authenticated `/v1/me` succeeded; `serverTime` is the server's clock (HTTP `Date`).
        /// Feeds the offline rule (`DownloadManager.noteServerContact(serverTime:)`).
        case serverContact(serverTime: Date)
        /// The server holds a pending renewal for a key this device never had: the device key
        /// was probably copied. The operator should revoke the device; it must re-enroll.
        case renewalConflict
    }

    struct Request: Sendable {
        var method = "GET"
        var path: String
        var query: [URLQueryItem] = []
        var headers: [String: String] = [:]
        var body: Data?
        var timeout: TimeInterval = 60

        init(_ method: String = "GET", _ path: String, query: [URLQueryItem] = [], headers: [String: String] = [:], body: Data? = nil) {
            self.method = method
            self.path = path
            self.query = query
            self.headers = headers
            self.body = body
        }
    }

    struct Response: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data

        /// The authenticated server's clock for this response: its HTTP `Date`, which the engine
        /// passes through as `X-Neptone-Server-Date` (a header the loopback proxy never makes
        /// up). Nil if the server sent none. Use it for `ChangePage.serverTime` and
        /// `MutationReceipt.serverTime`.
        var serverTime: Date? { header("X-Neptone-Server-Date").flatMap(Transport.parseHTTPDate) }

        func header(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    let engine: any TransportEngine
    let store: CredentialStore
    let keys: any DeviceKeyFactory
    let http: any LoopbackHTTP
    private let now: @Sendable () -> Date
    /// Test hook: dial this address instead of `api_address` / `enroll_address` (TLS names and
    /// pins are unchanged). Always nil in release builds.
    let connectOverride: String?
    /// Pause before retrying a redeem whose connection failed.
    let retryDelay: Duration
    private let broadcaster = Broadcaster<Event>()

    /// Per-launch secret for the loopback proxy (never persisted).
    private let token: String
    private var preferredPort: Int?
    private var endpoint: EngineEndpoint?
    private var active: DeviceCredential?
    /// True while `active` is the not-yet-confirmed pending credential.
    private var activeIsPending = false
    private var renewing = false
    /// True while `activatePending` confirms a renewed key. NeptoneD activates a pending key
    /// on its first use, and of two concurrent first uses the loser is refused with
    /// `device_denied`, so other requests wait for the confirmation instead of racing it.
    private var activating = false
    private var activationWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        secrets: any SecretStore,
        engine: any TransportEngine = GoTransportEngine.shared,
        keys: any DeviceKeyFactory = SystemDeviceKeyFactory(),
        http: any LoopbackHTTP = URLSessionLoopback(),
        connectOverride: String? = nil,
        retryDelay: Duration = .milliseconds(1_500),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.retryDelay = retryDelay
        self.engine = engine
        self.store = CredentialStore(secrets: secrets)
        self.keys = keys
        self.http = http
        self.connectOverride = connectOverride
        self.now = now
        var bytes = [UInt8](repeating: 0, count: 32)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        token = bytes.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated func events() -> AsyncStream<Event> { broadcaster.stream() }

    /// When the server reported a renewal by another holder of this device's key (see
    /// `Event.renewalConflict`); nil normally. Cleared by signing out or enrolling again.
    func renewalConflict() -> Date? { store.renewalConflict() }

    var isEnrolled: Bool { ((try? store.current()) ?? nil) != nil || ((try? store.pending()) ?? nil) != nil }

    /// The credential in use (or that would be used), for display and scheduling.
    func credential() -> DeviceCredential? {
        active ?? (try? store.pending()) ?? (try? store.current()) ?? nil
    }

    // MARK: Lifecycle

    /// Starts the engine with the stored credential (pending first, see `CredentialStore`).
    @discardableResult
    func start() async throws -> EngineEndpoint {
        await awaitActivation()
        if let endpoint { return endpoint }
        let current = try store.current()
        var pending = try store.pending()
        if let p = pending, p == current {
            try store.setPending(nil) // crashed between promote's two writes
            pending = nil
        }
        if let pending {
            do {
                return try await activatePending(pending, fallback: current)
            } catch let error as TransportError where error.isTransient {
                return try requireEndpoint() // keep using pending; confirm on the next success
            }
        }
        guard let current else { throw TransportError.notEnrolled }
        return try launch(current, pending: false)
    }

    func stop() {
        if let endpoint { engine.stop(endpoint) }
        endpoint = nil
        active = nil
        activeIsPending = false
    }

    /// Erases every credential (sign-out, revocation) and stops the engine.
    func eraseCredentials() {
        stop()
        try? store.eraseAll()
        try? store.secrets.set(nil, for: Self.enrollmentKeyAccount)
    }

    /// iOS may have torn down the proxy's listening socket while the app was suspended.
    func sceneWillEnterForeground() async {
        guard let endpoint else { return }
        var probe = URLRequest(url: URL(string: "http://127.0.0.1:\(endpoint.port)/_neptone/health")!)
        probe.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        probe.timeoutInterval = 2
        if let (_, response) = try? await http.data(for: probe), response.statusCode == 200 { return }
        restartEngine()
    }

    private func restartEngine() {
        guard let credential = active else { return }
        if let endpoint { engine.stop(endpoint) }
        endpoint = nil
        _ = try? launch(credential, pending: activeIsPending)
    }

    private func requireEndpoint() throws -> EngineEndpoint {
        guard let endpoint else { throw TransportError.notEnrolled }
        return endpoint
    }

    private func launch(_ credential: DeviceCredential, pending: Bool) throws -> EngineEndpoint {
        if let endpoint { engine.stop(endpoint) }
        endpoint = nil
        guard credential.notAfter > now() else { throw TransportError.credentialExpired }
        let key: any DeviceKey
        do {
            key = try keys.load(kind: credential.keyKind, representation: credential.keyData)
        } catch {
            throw TransportError.engine(EngineFailure(kind: .invalidInput, message: "device key unavailable: \(error)"))
        }
        do {
            let started = try engine.start(EngineConfiguration(credential: credential, connect: connectOverride,
                                                               port: preferredPort, token: token), key: key)
            endpoint = started
            preferredPort = started.port
            active = credential
            activeIsPending = pending
            return started
        } catch {
            if error.kind == .credentialExpired { throw TransportError.credentialExpired }
            throw TransportError.engine(error)
        }
    }

    /// Switches to the pending credential and confirms it with one request. On success it
    /// becomes current; if the server refuses it, the old credential is used again.
    private func activatePending(_ pending: DeviceCredential, fallback: DeviceCredential?) async throws -> EngineEndpoint {
        activating = true
        defer {
            activating = false
            let waiters = activationWaiters
            activationWaiters = []
            waiters.forEach { $0.resume() }
        }
        let started = try launch(pending, pending: true)
        do {
            _ = try await sendOnce(Request("GET", "/v1/me"), endpoint: started, mayReplay: false)
            try store.promotePending()
            activeIsPending = false
            broadcaster.send(.renewed(notAfter: pending.notAfter))
            return started
        } catch let error as TransportError where !error.isTransient {
            // The server refused the pending key (lapsed after the grace period, replaced,
            // revoked). The old key may still be valid; if it isn't, the next request says so.
            try store.setPending(nil)
            guard let fallback else { throw error }
            return try launch(fallback, pending: false)
        }
    }

    // MARK: Requests

    /// Sends a request through the engine. Retries once if the loopback hop failed (the proxy
    /// is restarted); never retries a request the server answered.
    func send(_ request: Request) async throws -> Response {
        let endpoint = try await start()
        try checkNotExpired()
        do {
            return try await sendOnce(request, endpoint: endpoint)
        } catch let error as TransportError {
            if case .loopback = error {
                await awaitActivation()
                restartEngine()
                return try await sendOnce(request, endpoint: try requireEndpoint())
            }
            throw error
        }
    }

    /// Like `send`, but decodes a 2xx JSON body.
    func json<T: Decodable>(_ type: T.Type, _ request: Request) async throws -> T {
        let response = try await send(request)
        do {
            return try JSONDecoder().decode(T.self, from: response.body)
        } catch {
            throw TransportError.invalidResponse("\(request.path): \(error)")
        }
    }

    /// Streams a response body (downloads). Errors are mapped like `send`.
    func bytes(_ request: Request) async throws -> (URLSession.AsyncBytes, Response) {
        let endpoint = try await start()
        try checkNotExpired()
        let urlRequest = try makeURLRequest(request, endpoint: endpoint)
        let (bytes, http) = try await perform { try await self.http.bytes(for: urlRequest) }
        let response = Response(status: http.statusCode, headers: Self.headers(http), body: Data())
        if http.statusCode >= 400 {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count > 16_384 { break }
            }
            throw note(TransportError.from(status: http.statusCode, headers: http.allHeaderFields, body: body)!)
        }
        return (bytes, response)
    }

    /// A URL AVFoundation (or anything that cannot set headers) can use directly. Valid for this
    /// process; the port and secret survive engine restarts.
    func capabilityURL(path: String, query: [URLQueryItem] = []) async throws -> URL {
        let endpoint = try await start()
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = endpoint.port
        components.path = "/_t/\(endpoint.token)" + path
        components.queryItems = query.isEmpty ? nil : query
        return components.url!
    }

    /// `GET /v1/me`. A success counts as server contact (see `Event.serverContact`).
    func me() async throws -> MeResponse {
        let response = try await send(Request("GET", "/v1/me"))
        let me: MeResponse
        do {
            me = try JSONDecoder().decode(MeResponse.self, from: response.body)
        } catch {
            throw TransportError.invalidResponse("/v1/me: \(error)")
        }
        if let serverTime = response.serverTime {
            broadcaster.send(.serverContact(serverTime: serverTime))
        }
        return me
    }

    /// RFC 9110 IMF-fixdate, e.g. `Sun, 13 Dec 2026 09:00:00 GMT`.
    nonisolated static func parseHTTPDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: text)
    }

    /// The server refuses an expired leaf in the handshake, so the app checks its own copy of
    /// `not_after` first instead of discovering it as a connection failure.
    var currentEndpoint: EngineEndpoint? { endpoint }

    func restartAfterLoopbackFailure() async {
        await awaitActivation()
        restartEngine()
    }

    /// Returns once no renewed key is being confirmed.
    func awaitActivation() async {
        while activating { await withCheckedContinuation { activationWaiters.append($0) } }
    }

    /// Whether a response to a request sent on `endpoint` may be about a key that is no longer
    /// this device's: the engine was relaunched since (a renewal), or the key was pending.
    func isStale(_ endpoint: EngineEndpoint, sentPending: Bool) -> Bool {
        sentPending || endpoint != self.endpoint
    }

    /// Confirms a pending key left unconfirmed by a transient failure, so a replay uses the
    /// key the server now holds. Returns the endpoint to replay on.
    func endpointForReplay() async -> EngineEndpoint? {
        await awaitActivation()
        if activeIsPending, let pending = active {
            _ = try? await activatePending(pending, fallback: try? store.current())
        }
        return endpoint
    }

    var isActivePending: Bool { activeIsPending }

    func checkCredentialValid() throws { try checkNotExpired() }

    private func checkNotExpired() throws {
        if let active, active.notAfter <= now() {
            throw note(TransportError.credentialExpired)
        }
    }

    private func sendOnce(_ request: Request, endpoint: EngineEndpoint, mayReplay: Bool = true) async throws -> Response {
        let sentPending = activeIsPending
        let urlRequest = try makeURLRequest(request, endpoint: endpoint)
        let (data, http) = try await perform { try await self.http.data(for: urlRequest) }
        if let error = TransportError.from(status: http.statusCode, headers: http.allHeaderFields, body: data) {
            // A request that raced a renewal's activation is refused for the key it carried
            // (the old key once the new one is used; the new one when a concurrent first use
            // activated it), not because the device was revoked. Replay it once on the
            // current credential instead of reporting a revocation.
            if case .deviceDenied = error, mayReplay, isStale(endpoint, sentPending: sentPending) {
                if let current = await endpointForReplay(), !activeIsPending {
                    return try await sendOnce(request, endpoint: current, mayReplay: false)
                }
                throw error
            }
            throw note(error)
        }
        return Response(status: http.statusCode, headers: Self.headers(http), body: data)
    }

    private func perform<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as URLError where error.code != .cancelled {
            throw TransportError.loopback(error.localizedDescription)
        }
    }

    private func makeURLRequest(_ request: Request, endpoint: EngineEndpoint) throws -> URLRequest {
        guard request.path.hasPrefix("/v1/") else { throw TransportError.invalidResponse("path must start with /v1/") }
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = endpoint.port
        components.path = request.path
        components.queryItems = request.query.isEmpty ? nil : request.query
        guard let url = components.url else { throw TransportError.invalidResponse("bad path") }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = request.timeout
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        if request.body != nil, request.headers["Content-Type"] == nil {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        urlRequest.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        return urlRequest
    }

    /// Publishes account-level failures so the app can react (sign-in prompt, erase on revoke).
    func note(_ error: TransportError) -> TransportError {
        switch error {
        case .deviceDenied where !activeIsPending: broadcaster.send(.deviceDenied)
        case .credentialExpired where !activeIsPending: broadcaster.send(.credentialExpired)
        case .accountDisabled: broadcaster.send(.accountDisabled)
        default: break
        }
        return error
    }

    private static func headers(_ response: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, let value = value as? String { out[key] = value }
        }
        return out
    }

    // MARK: Enrollment

    static let enrollmentKeyAccount = "neptoned.enrollment-key"

    /// The key generated for an enrollment code, kept until the code is redeemed so a lost
    /// response can be retried with the same key and code (the server replays 200).
    private struct EnrollmentKey: Codable {
        var code: String
        var expiresAt: Date
        var kind: DeviceKeyKind
        var data: Data
    }

    struct Enrollment: Sendable {
        var credential: DeviceCredential
        var me: MeResponse?
        var replayed: Bool
    }

    /// Trust-order steps 2–7 for a strictly parsed payload (step 1).
    func enroll(_ payload: EnrollmentPayload) async throws -> Enrollment {
        guard payload.expiresAt > now() else { throw EngineFailure(kind: .invalidInput, message: "enrollment code expired") }
        // Step 2: a fresh key (reused only for a retry of the same code).
        let key = try enrollmentKey(for: payload)
        let csr = try CertificateRequest.pem(key: key, challenge: payload.code)
        let request = EngineEnrollRequest(
            server_name: payload.serverName, enroll_address: payload.enrollAddress, api_address: payload.apiAddress,
            server_ca_sha256: payload.serverCASHA256, code: payload.code,
            expires_at: Int64(payload.expiresAt.timeIntervalSince1970), csr_pem: csr,
            public_key: key.publicKeyRaw.base64EncodedString(), connect: connectOverride, timeout_ms: 20_000
        )
        // Steps 3–5 in the engine; step 7: one automatic retry if the response was lost.
        let engine = engine
        var result: EngineEnrollResult
        do {
            result = try await Self.detached { try engine.enroll(request) }
        } catch let failure as EngineFailure where failure.kind == .network && payload.expiresAt > now() {
            // Wait out NeptoneD's per-source connection budget (4 new per second) first.
            try await Task.sleep(for: retryDelay)
            result = try await Self.detached { try engine.enroll(request) }
        }
        // Step 6: persist key, chain and the pinned root; use them for api_address only.
        let response = result.response
        let credential = DeviceCredential(
            keyKind: key.kind, keyData: key.persistentRepresentation, publicKey: key.publicKeyRaw,
            chainPEM: response.certificate_chain_pem, rootPEM: result.root_pem,
            serverName: response.server_name, apiAddress: response.api_address,
            deviceID: response.device_id, accountID: response.account_id, deviceURI: response.device_uri,
            notAfter: Date(timeIntervalSince1970: TimeInterval(response.not_after)), issuedAt: now()
        )
        stop()
        try store.setPending(nil)
        try store.setRenewalKey(nil)
        try store.setRenewalConflict(nil)
        try store.setCurrent(credential)
        try? store.secrets.set(nil, for: Self.enrollmentKeyAccount)
        let me = try? await self.me()
        return Enrollment(credential: credential, me: me, replayed: result.status == 200)
    }

    private func enrollmentKey(for payload: EnrollmentPayload) throws -> any DeviceKey {
        if let data = try store.secrets.data(for: Self.enrollmentKeyAccount),
           let saved = try? JSONDecoder().decode(EnrollmentKey.self, from: data),
           saved.code == payload.code, saved.expiresAt > now(),
           let key = try? keys.load(kind: saved.kind, representation: saved.data) {
            return key
        }
        let key = try keys.makeKey()
        let saved = EnrollmentKey(code: payload.code, expiresAt: payload.expiresAt, kind: key.kind, data: key.persistentRepresentation)
        try store.secrets.set(try JSONEncoder().encode(saved), for: Self.enrollmentKeyAccount)
        return key
    }

    private static func detached<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try body() }.value
    }

    // MARK: Renewal

    enum RenewalOutcome: Hashable, Sendable {
        case notDue(renewAfter: Date)
        case renewed(notAfter: Date)
        /// The server does not offer renewal now (`renewal_available` false).
        case unavailable
        /// `409 renewal_pending` for a key this device does not hold: the device key was
        /// probably copied and the copy renewed. See `renewalConflict()`.
        case keyConflict
    }

    /// How long NeptoneD keeps a pending renewal (`renewal_grace_hours`, default 24).
    static let renewalGrace: TimeInterval = 24 * 3_600

    /// Renews the certificate when it is past `renew_after` (half its life). Safe to call often.
    @discardableResult
    func renewIfDue(force: Bool = false) async throws -> RenewalOutcome {
        _ = try await start()
        guard let current = active else { throw TransportError.notEnrolled }
        if activeIsPending {
            // A renewed key cannot renew before its first use: confirm it instead.
            _ = try await activatePending(current, fallback: try store.current())
            return .renewed(notAfter: current.notAfter)
        }
        if !force, store.renewalConflict() != nil { return .keyConflict }
        // A renewal interrupted after its key was saved is resumed whatever the schedule says.
        let interrupted = try store.renewalKey().map { $0.publicKey != current.publicKey } ?? false
        // Ask the server only near the locally computed half-life (it is authoritative then).
        if !force, !interrupted, now() < current.renewAfter.addingTimeInterval(-3_600) {
            return .notDue(renewAfter: current.renewAfter)
        }
        var renewAfter = current.renewAfter
        var available = true
        if let certificate = try? await me().certificate {
            renewAfter = Date(timeIntervalSince1970: TimeInterval(certificate.renew_after))
            available = certificate.renewal_available
        }
        guard force || interrupted || now() >= renewAfter else { return .notDue(renewAfter: renewAfter) }
        guard available || interrupted else { return .unavailable }
        return try await renew(current)
    }

    /// The key for this renewal: the saved one if an earlier attempt may have reached the
    /// server, else a fresh key, saved before its CSR is sent.
    private func renewalKey(for current: DeviceCredential) throws -> any DeviceKey {
        if let saved = try store.renewalKey(), saved.publicKey != current.publicKey,
           now().timeIntervalSince(saved.createdAt) < Self.renewalGrace,
           let key = try? keys.load(kind: saved.kind, representation: saved.data), key.publicKeyRaw == saved.publicKey {
            return key
        }
        let key = try keys.makeKey()
        try store.setRenewalKey(.init(kind: key.kind, data: key.persistentRepresentation, publicKey: key.publicKeyRaw, createdAt: now()))
        return key
    }

    private func renew(_ current: DeviceCredential) async throws -> RenewalOutcome {
        guard !renewing else { return .notDue(renewAfter: current.renewAfter) }
        renewing = true
        defer { renewing = false }

        // Phase 0: the key is in the Keychain before the server hears of it.
        var key = try renewalKey(for: current)
        var response: RenewalResponse?
        var refreshedKey = false
        send: while response == nil {
            let csr = try CertificateRequest.pem(key: key, challenge: nil)
            let body = try JSONEncoder().encode(["csr_pem": csr])
            let request = Request("POST", "/v1/me/certificate", body: body)
            for attempt in 0..<2 where response == nil {
                do {
                    response = try await json(RenewalResponse.self, request)
                } catch let error as TransportError {
                    switch error {
                    case _ where error.isTransient && attempt == 0:
                        continue // the response may be lost: replay the same key
                    case _ where error.isTransient:
                        throw error // keep the key; the next attempt replays it
                    case .server(409, let problem) where problem?.code == "renewal_pending":
                        // This device saves its renewal key before sending it and replays only
                        // that key, so a pending renewal it does not hold came from elsewhere.
                        try? store.setRenewalKey(nil)
                        try? store.setRenewalConflict(now())
                        broadcaster.send(.renewalConflict)
                        return .keyConflict
                    case .server(409, let problem) where problem?.code == "key_not_fresh" && !refreshedKey:
                        // The server has seen this key before (its key history): make a new
                        // one, saved first like any renewal key, and try once more.
                        refreshedKey = true
                        try? store.setRenewalKey(nil)
                        key = try keys.makeKey()
                        try store.setRenewalKey(.init(kind: key.kind, data: key.persistentRepresentation, publicKey: key.publicKeyRaw, createdAt: now()))
                        continue send
                    default:
                        // A second key_not_fresh, invalid_csr, refusals: this key is done with.
                        try? store.setRenewalKey(nil)
                        throw error
                    }
                }
            }
        }
        guard let response else { throw TransportError.invalidResponse("renewal") }
        guard response.device_id == current.deviceID, response.device_uri == current.deviceURI else {
            try? store.setRenewalKey(nil)
            throw TransportError.invalidResponse("renewal changed the device identity")
        }
        do {
            try engine.verifyIssued(EngineVerifyRequest(
                chain_pem: response.certificate_chain_pem, server_ca_pem: response.server_ca_pem,
                pinned_root_pem: current.rootPEM, public_key: key.publicKeyRaw.base64EncodedString(),
                device_uri: current.deviceURI, not_after: response.not_after))
        } catch {
            try? store.setRenewalKey(nil)
            throw TransportError.engine(error)
        }
        var renewed = current
        renewed.keyKind = key.kind
        renewed.keyData = key.persistentRepresentation
        renewed.publicKey = key.publicKeyRaw
        renewed.chainPEM = response.certificate_chain_pem
        renewed.notAfter = Date(timeIntervalSince1970: TimeInterval(response.not_after))
        renewed.issuedAt = now()
        // Phase 1: key and chain together, in one write; the bare key is no longer needed.
        try store.setPending(renewed)
        try? store.setRenewalKey(nil)
        // Phase 2: one authenticated request with the new key activates it, then promote.
        do {
            _ = try await activatePending(renewed, fallback: current)
        } catch let error as TransportError where error.isTransient {
            // Stays pending; `start()` confirms it next time.
        }
        return .renewed(notAfter: renewed.notAfter)
    }
}
