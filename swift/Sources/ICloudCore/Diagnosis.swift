/// One step of a connection check: what was tried, whether it worked and how long it took.
///
/// Failures are described in our own words plus a status or error code, never the upstream error
/// text, which can echo the Apple ID.
public struct DiagnosisStep: Sendable, Equatable {
    public var step: String
    public var ok: Bool
    public var elapsed: Duration
    public var detail: String?
    public var error: String?
    /// The step failed because iCloud rejected the credentials.
    public var credentialsRejected: Bool

    public init(
        step: String,
        ok: Bool,
        elapsed: Duration,
        detail: String? = nil,
        error: String? = nil,
        credentialsRejected: Bool = false
    ) {
        self.step = step
        self.ok = ok
        self.elapsed = elapsed
        self.detail = detail
        self.error = error
        self.credentialsRejected = credentialsRejected
    }
}

/// The result of checking a CalDAV or CardDAV connection. Hosts are reported, never full URLs:
/// iCloud paths contain the account's numeric id.
public struct DAVDiagnosis: Sendable, Equatable {
    public var ok: Bool
    /// The host discovery started at.
    public var host: String
    /// The account's shard host its home lives on, such as `p42-caldav.icloud.com`.
    public var homeHost: String?
    public var steps: [DiagnosisStep]

    public init(ok: Bool, host: String, homeHost: String? = nil, steps: [DiagnosisStep]) {
        self.ok = ok
        self.host = host
        self.homeHost = homeHost
        self.steps = steps
    }
}
