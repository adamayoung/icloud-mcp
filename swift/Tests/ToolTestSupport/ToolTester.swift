import Foundation
import ICloudCore
public import JSONKit
public import MCPToolKit
public import ServerSupport
import Synchronization
import TestSupport

/// Calls tools the way the server does, without HTTP, and records what they log and report.
///
/// ```swift
/// let tester = try ToolTester(MailTools(connector: FakeMail()))
/// let output = await tester.call("mail_mark_read", ["uid": 1, "folder": "INBOX"])
/// ```
public final class ToolTester: Sendable {
    public static let appleID = "me@icloud.com"
    public static let appPassword = "abcd-efgh-ijkl-mnop"

    public let registry: ToolRegistry
    public let confirmations = FakeConfirmations()
    private let state = Mutex(State())

    private struct State {
        var lines: [String] = []
        var authFailures = 0
    }

    public init(_ modules: any ToolModule...) {
        registry = ToolRegistry(modules)
    }

    /// The log lines so far.
    public var logged: [String] { state.withLock { $0.lines } }
    /// The audit lines so far.
    public var audits: [JSON] {
        logged.compactMap { try? JSON(parsing: $0) }.filter { $0["msg"] == "audit" }
    }
    /// How often a tool reported that iCloud rejected the credentials.
    public var authFailures: Int { state.withLock { $0.authFailures } }

    /// Whether the password or Apple ID reached the log. Check it at the end of every tool's tests.
    public var logHoldsCredentials: Bool {
        logged.contains { $0.contains(Self.appPassword) || $0.contains(Self.appleID) }
    }

    /// A tool's answer. A tool that doesn't exist answers with an error.
    @discardableResult
    public func call(_ name: String, _ arguments: JSONObject = [:]) async throws -> ToolOutput {
        let context = ToolContext(
            credentials: try AppleCredentials(appleID: Self.appleID, appPassword: Self.appPassword),
            logger: ServerLogger(level: .debug) { line in self.state.withLock { $0.lines.append(line) } },
            client: .basic,
            confirmations: confirmations,
            onAuthFailure: { self.state.withLock { $0.authFailures += 1 } }
        )
        return try await registry.call(name, arguments: arguments, context: context)
    }

    /// Previews a write and commits it with the token the preview gave.
    public func confirm(
        _ name: String, _ arguments: JSONObject
    ) async throws -> (preview: ToolOutput, done: ToolOutput) {
        let preview = try await call(name, arguments)
        guard let token = preview.structured?["confirmToken"] else { return (preview, preview) }
        var confirmed = arguments
        confirmed["confirmToken"] = token
        return (preview, try await call(name, confirmed))
    }
}

/// Confirm tokens kept in memory. The real ones are tested with `WriteConfirmer`.
public final class FakeConfirmations: WriteConfirmations {
    private struct Issued {
        let tool: String
        let claim: ConfirmClaim
        var used = false
        var expired = false
    }

    private let issued = Mutex<[String: Issued]>([:])

    public init() {}

    /// Makes every token issued so far too old.
    public func expireAll() {
        issued.withLock { issued in for token in issued.keys { issued[token]?.expired = true } }
    }

    public func issue(tool: String, binding: String) -> IssuedConfirmation {
        let expiresAt = Date(timeIntervalSince1970: 1_800_000_000)
        return issued.withLock { issued in
            let token = "token-\(issued.count + 1)"
            issued[token] = Issued(
                tool: tool, claim: ConfirmClaim(binding: binding, id: token, expiresAt: expiresAt))
            return IssuedConfirmation(confirmToken: token, expiresAt: expiresAt)
        }
    }

    public func check(tool: String, token: String) throws(ConfirmRefusal) -> ConfirmClaim {
        guard let known = issued.withLock({ $0[token] }), known.tool == tool else { throw .invalid }
        if known.expired { throw .expired }
        return known.claim
    }

    public func consume(_ claim: ConfirmClaim) -> Bool {
        issued.withLock { issued in
            guard issued[claim.id]?.used == false else { return false }
            issued[claim.id]?.used = true
            return true
        }
    }
}

/// What the TypeScript server tells clients about its tools.
public enum GoldenTools {
    /// The `tools/list` entry a tool must have. Nil when there is no such tool.
    public static func listing(of name: String) throws -> JSON? {
        try all().first { $0["name"] == .string(name) }
    }

    /// Every entry, in order.
    public static func all() throws -> [JSON] {
        let file = RepoPaths.fixtures.appending(path: "mcp/tools-list.2025-11-25.json")
        return try JSON(parsing: Data(contentsOf: file))["tools"]?.arrayValue ?? []
    }
}
