/// What the iCloud modules throw. Every message is ours and safe to show to a model: it never holds
/// credentials, the Apple ID, a feed URL or text that iCloud or a socket sent back.
public enum ICloudError: Error, Sendable, Equatable {
    /// iCloud rejected the Apple ID or app-specific password (IMAP authentication failure, DAV 401).
    /// Callers report this to the failed-sign-in limiter.
    case authenticationRejected

    /// The folder, message, calendar, event or contact does not exist. The message says which and
    /// how to find valid ones.
    case notFound(String)

    /// The caller asked for something that cannot be done as asked, and nothing was changed.
    case refused(String)

    /// The item changed after the preview was made (a failed `If-Match`, another UIDVALIDITY), so
    /// nothing was written and a new preview is needed.
    case changedSincePreview(String)

    /// A write was sent but iCloud never said whether it worked. It may have been applied, so this
    /// must not read as "nothing happened, try again".
    case unconfirmedWrite(String)

    /// The content is over a size or time limit and was not read.
    case limitExceeded(String)

    /// iCloud could not be reached or answered with something unusable. Carries only a status or
    /// error code for the log, never upstream text.
    case unavailable(Upstream)

    /// A status or code that says what failed without quoting the server.
    public struct Upstream: Sendable, Equatable {
        /// HTTP status of a DAV answer, if there was one.
        public var status: Int?
        /// A short code such as `SEARCH_REFUSED`, `STATUS_FAILED` or `ETIMEDOUT`.
        public var code: String?

        public init(status: Int? = nil, code: String? = nil) {
            self.status = status
            self.code = code
        }
    }
}
