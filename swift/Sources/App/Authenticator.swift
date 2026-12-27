import Foundation
import HTTPTypes
import Hummingbird
import ICloudCore
import JSONKit
import ServerSupport

/// The part of the sign-in server that `/mcp` needs: who an access token stands for.
struct BearerAuth: Sendable {
    struct Caller: Sendable {
        var credentials: AppleCredentials
        var client: CallerClient
    }

    /// Nil when the token is forged, expired or not an access token.
    var caller: @Sendable (_ token: String) -> Caller?
    /// Where `WWW-Authenticate` points clients to find out how to sign in.
    var resourceMetadataURL: String
}

/// Finds the caller's Apple credentials: HTTP Basic (Claude Code and other clients that send headers)
/// or, when sign-in is on, an access token this server issued. Runs before the body is read, so a
/// request without them costs almost nothing.
struct Authenticator: Sendable {
    enum Scheme: String, Sendable {
        case basic
        case bearer
    }

    struct Caller: Sendable {
        let credentials: AppleCredentials
        let address: String
        let scheme: Scheme
        let client: CallerClient
        /// The place a password takes while iCloud has not said whether it is right.
        let hold: FailedAuthLimiter.Hold?
    }

    enum Outcome {
        case accepted(Caller)
        case refused(Response)
    }

    let limiter: FailedAuthLimiter
    /// Lower-case Apple IDs that may call. Empty allows any.
    let allowedAppleIDs: [String]
    let bearer: BearerAuth?
    let logger: ServerLogger

    func authenticate(_ header: String?, from address: String) -> Outcome {
        let header = header?.trimmingCharacters(in: .whitespaces) ?? ""

        // A token only ever holds a password iCloud already accepted, so there is nothing to guess and
        // no limit to apply: all of Claude's hosted traffic shares a few addresses, which one would
        // only lock out.
        if let bearer, let match = header.wholeMatch(of: /(?i:Bearer)[ \t]+([A-Za-z0-9._~+\/\-]+=*)/) {
            guard let caller = bearer.caller(String(match.1)) else {
                logger.info("auth rejected", ["ip": .string(address), "reason": "invalid_token"])
                return .refused(challenge(error: "invalid_token"))
            }
            guard allows(caller.credentials) else { return .refused(notAllowed(address)) }
            return .accepted(
                Caller(
                    credentials: caller.credentials, address: address, scheme: .bearer, client: caller.client,
                    hold: nil))
        }

        if let wait = limiter.retryAfter(address) { return .refused(tooMany(address, wait)) }

        // What well-behaved clients send before they know a sign-in is needed, so it isn't a failure.
        guard !header.isEmpty else {
            logger.info("auth rejected", ["ip": .string(address), "reason": "missing"])
            return .refused(challenge())
        }
        guard let credentials = Self.basicCredentials(header) else {
            limiter.recordFailure(address)
            logger.info("auth rejected", ["ip": .string(address), "reason": "malformed"])
            return .refused(challenge())
        }
        guard allows(credentials) else {
            limiter.recordFailure(address)
            return .refused(notAllowed(address))
        }

        // Only iCloud can say whether the password is right, so it counts as a possible failure until
        // the request is done.
        switch limiter.begin(address, appleID: credentials.appleID, appPassword: credentials.appPassword) {
        case .refused(let wait):
            return .refused(tooMany(address, wait))
        case .allowed(let hold):
            return .accepted(
                Caller(credentials: credentials, address: address, scheme: .basic, client: .basic, hold: hold)
            )
        }
    }

    /// The credentials in `Basic base64(appleID:appPassword)`. The password may contain colons; an
    /// Apple ID can't.
    static func basicCredentials(_ header: String) -> AppleCredentials? {
        guard let match = header.wholeMatch(of: /(?i:Basic)[ \t]+([A-Za-z0-9+\/]+={0,2})/),
            let data = Data(base64Encoded: String(match.1))
        else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard let colon = text.unicodeScalars.firstIndex(of: ":") else { return nil }
        let appleID = String(text[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
        let password = String(text.unicodeScalars[text.unicodeScalars.index(after: colon)...])
        return try? AppleCredentials(appleID: appleID, appPassword: password)
    }

    private func allows(_ credentials: AppleCredentials) -> Bool {
        allowedAppleIDs.isEmpty || allowedAppleIDs.contains(credentials.appleID.lowercased())
    }

    private func challenge(error: String? = nil) -> Response {
        let value: String
        if let bearer {
            let detail = error.map { "error=\"\($0)\", " } ?? ""
            value = "Bearer \(detail)resource_metadata=\"\(bearer.resourceMetadataURL)\""
        } else {
            value = #"Basic realm="icloud-mcp", charset="UTF-8""#
        }
        return .rpcError(.unauthorized, -32001, "Authentication required").adding(.wwwAuthenticate, value)
    }

    private func notAllowed(_ address: String) -> Response {
        logger.warn("auth rejected", ["ip": .string(address), "reason": "apple_id_not_allowed"])
        return .rpcError(.forbidden, -32003, "This Apple ID is not allowed on this server")
    }

    private func tooMany(_ address: String, _ wait: TimeInterval) -> Response {
        logger.warn("auth rate limited", ["ip": .string(address)])
        return .rpcError(.tooManyRequests, -32029, "Too many failed authentication attempts")
            .adding(.retryAfter, String(Int(wait.rounded(.up))))
    }
}
