public import ICloudCore
public import JSONKit
public import ServerSupport

/// What a tool needs to know about the request it answers. Made for every HTTP request, so nothing
/// here outlives the request that carried it.
public struct ToolContext: Sendable {
    /// The caller's Apple ID and app-specific password. Pass them to an iCloud module; never log or
    /// return them.
    public let credentials: AppleCredentials
    /// Tagged with the request's id.
    public let logger: ServerLogger
    /// Who is calling, for the audit log.
    let client: CallerClient
    let confirmations: any WriteConfirmations
    private let onAuthFailure: @Sendable () -> Void

    public init(
        credentials: AppleCredentials,
        logger: ServerLogger,
        client: CallerClient = .unknown,
        confirmations: any WriteConfirmations,
        onAuthFailure: @escaping @Sendable () -> Void
    ) {
        self.credentials = credentials
        self.logger = logger
        self.client = client
        self.confirmations = confirmations
        self.onAuthFailure = onAuthFailure
    }

    /// Counts towards the caller's failed sign-ins. The registry calls this for every
    /// ``ICloudError/authenticationRejected`` a tool throws. A tool calls it only when it reports a
    /// rejection inside a successful answer, as the connection checks do.
    public func reportAuthFailure() { onAuthFailure() }
}

/// What a write tool gets: the request, and the one way to change anything.
public struct WriteContext: Sendable {
    public let request: ToolContext
    public var credentials: AppleCredentials { request.credentials }
    public var logger: ServerLogger { request.logger }

    let tool: String
    let arguments: JSONObject
    let claim: ConfirmClaim?

    /// Preview, then commit.
    ///
    /// - Called without a confirm token: returns the preview and a token, and changes nothing.
    /// - Called with one: works the plan out again. If the arguments or iCloud's state no longer match
    ///   what was previewed, returns the new preview with a new token. Otherwise uses the token up and
    ///   commits, and logs one audit line whether that worked or not.
    ///
    /// Once started, a commit runs to its end even if the request is cancelled, so the audit line
    /// always says what happened.
    ///
    /// - Parameters:
    ///   - plan: Works out what would change from iCloud's current state, and changes nothing. Throw
    ///     to refuse the write. Runs on both calls, so the same state must give the same preview.
    ///   - preview: What to show the user: no timestamps, and nothing that differs between two runs.
    ///   - commit: Makes the planned change and returns what to tell the caller.
    ///   - audit: Labels for the audit line. The result is nil when the commit failed. Ids, folders, a
    ///     subject or title and counts only: never bodies, notes, addresses or anything secret.
    public func confirm<Plan: Sendable>(
        plan: () async throws -> Plan,
        preview: (Plan) throws -> JSONObject,
        commit: @escaping @Sendable (Plan) async throws -> JSONObject,
        audit: @escaping @Sendable (Plan, JSONObject?) -> JSONObject
    ) async throws -> WriteOutcome {
        let plan = try await plan()
        let shown = try preview(plan)
        let binding = bindingHash([
            "tool": .string(tool), "args": .object(arguments), "preview": .object(shown),
        ])

        guard let claim, claim.binding == binding else {
            let issued = try request.confirmations.issue(tool: tool, binding: binding)
            return WriteOutcome(json: [
                "status": claim == nil ? "preview" : "changed",
                "note": claim == nil
                    ? nil
                    : .string(
                        "The arguments or the item changed since the preview, so nothing was done. "
                            + "This is the new preview."),
                "preview": .object(shown),
                "confirmToken": .string(issued.confirmToken),
                "expiresAt": .string(issued.expiresAt.iso8601Milliseconds),
                "next": .string(
                    "Nothing has changed yet. Show this preview to the user. If they agree, call "
                        + "\(tool) again with the same arguments plus this confirmToken."),
            ])
        }

        guard request.confirmations.consume(claim) else {
            throw WriteConfirmationError(tool: tool, reason: .used)
        }
        let result = try await Task { [tool, request] in
            func log(_ outcome: AuditEvent.Outcome, _ result: JSONObject?) {
                AuditEvent(tool: tool, outcome: outcome, client: request.client, target: audit(plan, result))
                    .write(to: request.logger)
            }
            do {
                let result = try await commit(plan)
                log(.done, result)
                return result
            } catch {
                log(.failed, nil)
                throw error
            }
        }.value
        return WriteOutcome(json: (["status": "done"] as JSONObject).merging(result))
    }
}

/// What a write tool returns. Only ``WriteContext/confirm(plan:preview:commit:audit:)`` makes one, so
/// a write tool cannot answer without going through it.
public struct WriteOutcome: Sendable {
    let json: JSONObject
}

/// A confirm token was refused, and nothing was changed.
struct WriteConfirmationError: Error, Equatable {
    let tool: String
    let reason: ConfirmRefusal

    var message: String {
        let again = "Nothing was changed. Call \(tool) again without confirmToken to get a new preview."
        return switch reason {
        case .expired: "That confirmToken has expired. \(again)"
        case .used: "That confirmToken has already been used. \(again)"
        case .invalid: "That confirmToken is not valid for this action or account. \(again)"
        }
    }
}
