public import ICloudCore

/// iCloud Mail over IMAP: the real ``MailConnecting``.
///
/// Every call opens its own connection with the request's credentials and closes it before it
/// returns. Nothing is pooled, cached or kept between calls, and the IMAP client logs nothing.
public struct ICloudMailConnector: MailConnecting {
    private let host: String
    private let port: Int
    private let security: IMAPConnection.Security
    private let limits: IMAPConnection.Limits
    private let advice: MailAdvice

    /// Connects to `endpoints`' IMAP server over implicit TLS, checking its certificate and name.
    ///
    /// - Parameter advice: What error messages tell the caller to do next.
    public init(endpoints: ICloudEndpoints = .production, advice: MailAdvice = .plain) {
        self.init(
            host: endpoints.imapHost, port: endpoints.imapPort, security: .tls, limits: .init(),
            advice: advice)
    }

    init(
        host: String, port: Int, security: IMAPConnection.Security, limits: IMAPConnection.Limits,
        advice: MailAdvice = .plain
    ) {
        self.advice = advice
        self.host = host
        self.port = port
        self.security = security
        self.limits = limits
    }

    #if DEBUG
        /// For a test IMAP server on this machine, without TLS. Not compiled into release builds.
        public static func plaintextForTests(endpoints: ICloudEndpoints) -> ICloudMailConnector {
            ICloudMailConnector(
                host: endpoints.imapHost, port: endpoints.imapPort, security: .plaintextForTests,
                limits: .init())
        }
    #endif

    private func open(_ credentials: AppleCredentials) async throws -> IMAPSession {
        try await mappingFailures(advice) {
            try await IMAPSession.open(
                host: host, port: port, security: security, credentials: credentials, limits: limits)
        }
    }

    /// Runs `work` and logs the connection out however it ends.
    private func with<Result: Sendable>(
        _ session: IMAPSession, _ work: () async throws -> Result
    ) async throws -> Result {
        let result: Result
        do {
            result = try await work()
        } catch {
            await session.logout()
            throw error
        }
        await session.logout()
        return result
    }

    public func withReadSession<Result: Sendable>(
        _ credentials: AppleCredentials,
        _ work: @Sendable (any MailReadSession) async throws -> Result
    ) async throws -> Result {
        let session = try await open(credentials)
        let reader = MailReader(client: ReadOnlyIMAPSession(session: session), text: .live, advice: advice)
        return try await with(session) { try await work(IMAPMailReadSession(reader: reader)) }
    }

    public func withWriteSession<Result: Sendable>(
        _ credentials: AppleCredentials,
        _ work: @Sendable (any MailWriteSession) async throws -> Result
    ) async throws -> Result {
        let session = try await open(credentials)
        let writer = MailWriter(reader: MailReader(client: session, text: .live, advice: advice))
        return try await with(session) { try await work(IMAPMailWriteSession(writer: writer)) }
    }

    public func searchAllFolders(
        _ search: AllFoldersSearch,
        credentials: AppleCredentials
    ) async throws -> AllFoldersSearchResult {
        let session = try await open(credentials)
        var searcher = AllFoldersSearcher(
            primary: MailReader(client: ReadOnlyIMAPSession(session: session), text: .live, advice: advice))
        searcher.openExtra = {
            MailReader(
                client: ReadOnlyIMAPSession(session: try await self.open(credentials)), text: .live,
                advice: advice)
        }
        let ready = searcher
        return try await with(session) {
            try await mappingFailures(advice) { try await ready.search(search) }
        }
    }

    public func verifyLogin(_ credentials: AppleCredentials) async throws {
        try await open(credentials).logout()
    }

    public func diagnose(_ credentials: AppleCredentials) async -> MailDiagnosis {
        var diagnosis = MailDiagnosis(ok: false, host: host, port: port, authenticated: false, steps: [])
        let clock = ContinuousClock()
        var started = clock.now

        func step<Value>(
            _ name: String, _ work: () async throws -> Value, detail: (Value) -> String? = { _ in nil }
        ) async -> Value? {
            started = clock.now
            do {
                let value = try await work()
                diagnosis.steps.append(
                    .init(step: name, ok: true, elapsed: clock.now - started, detail: detail(value)))
                return value
            } catch {
                let rejected = (error as? ICloudError) == .authenticationRejected
                // A short code at most: never the server's or the socket's own words.
                var text = "IMAP request failed"
                if case .unavailable(let upstream)? = error as? ICloudError, let code = upstream.code {
                    text += " (\(code))"
                }
                diagnosis.steps.append(
                    .init(
                        step: name, ok: false, elapsed: clock.now - started,
                        error: rejected ? "iCloud rejected the Apple ID or app-specific password" : text,
                        credentialsRejected: rejected))
                return nil
            }
        }

        guard let session = await step("connect and log in", { try await open(credentials) }) else {
            return diagnosis
        }
        diagnosis.authenticated = true
        let reader = MailReader(client: ReadOnlyIMAPSession(session: session), text: .live, advice: advice)
        diagnosis.server = await IMAPMailReadSession(reader: reader).serverInfo
        // LIST and STATUS only: no mailbox is opened.
        let folders = await step(
            "list folders", { try await mappingFailures(advice) { try await reader.folders() } },
            detail: { "\($0.count) folders" })
        let inbox = await step(
            "status INBOX",
            { try await mappingFailures(advice) { try await reader.mailboxState(of: "INBOX") } },
            detail: { "\($0.messages.map(String.init) ?? "?") messages" })
        diagnosis.ok = folders != nil && inbox != nil
        await session.logout()
        return diagnosis
    }
}
