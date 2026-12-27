import ICloudCore
public import JSONKit
public import ServerSupport

/// Every tool the server has, and the one way to call them: arguments are checked, calls are counted,
/// writes are confirmed and errors become answers here, so no tool can skip any of it.
public struct ToolRegistry: Sendable {
    /// There is no tool with this name.
    public struct UnknownTool: Error, Equatable {
        public let name: String
    }

    private struct Entry: Sendable {
        let tool: ToolDefinition
        let module: any ToolModule
    }

    /// Every tool, in the order of the modules.
    public let tools: [ToolDefinition]
    private let entries: [String: Entry]

    public init(_ modules: [any ToolModule]) {
        var tools: [ToolDefinition] = []
        var entries: [String: Entry] = [:]
        for module in modules {
            for tool in module.tools {
                precondition(entries[tool.name] == nil, "Two tools are called \(tool.name)")
                entries[tool.name] = Entry(tool: tool, module: module)
                tools.append(tool)
            }
        }
        self.tools = tools
        self.entries = entries
    }

    /// Calls a tool.
    ///
    /// - Parameter limiter: Counts the call against the account's limits. Calls with arguments that
    ///   don't fit the schema aren't counted.
    public func call(
        _ name: String,
        arguments: JSONObject,
        context: ToolContext,
        limiter: ToolCallLimiter? = nil
    ) async throws(UnknownTool) -> ToolOutput {
        guard let entry = entries[name] else { throw UnknownTool(name: name) }
        let tool = entry.tool

        var report = ArgumentReport()
        let parsed = ToolArguments(reading: arguments, as: tool.parameters, &report)
        guard report.problems.isEmpty else {
            return .error(
                "Input validation error: Invalid arguments for tool \(name): "
                    + report.problems.joined(separator: ", "))
        }

        if let refusal = limiter?.take(appleID: context.credentials.appleID, kind: tool.kind) {
            context.logger.warn(
                "tool call rate limited",
                [
                    "tool": .string(name), "kind": .string(refusal.kind.rawValue),
                    "limit": .int(refusal.window.limit), "windowSeconds": .double(refusal.window.seconds),
                ])
            return .error(refusal.message(tool: name))
        }

        do {
            switch tool.handler {
            case .read(let handler):
                return try await handler(parsed, context)
            case .write(let handler):
                return .json(try await handler(parsed, writeContext(context, tool, parsed)).json)
            }
        } catch {
            return .error(describe(error, from: entry, context))
        }
    }

    /// Checks the confirm token, if there is one, before the tool connects to anything.
    private func writeContext(
        _ context: ToolContext, _ tool: ToolDefinition, _ arguments: ToolArguments
    ) throws -> WriteContext {
        var own = arguments.json
        own["confirmToken"] = nil
        var claim: ConfirmClaim?
        if let token = try arguments[ToolDefinition.confirmToken] {
            do {
                claim = try context.confirmations.check(tool: tool.name, token: token)
            } catch {
                throw WriteConfirmationError(tool: tool.name, reason: error)
            }
        }
        return WriteContext(request: context, tool: tool.name, arguments: own, claim: claim)
    }

    /// What to tell the model about an error, after logging it and counting a rejected sign-in.
    private func describe(_ error: any Error, from entry: Entry, _ context: ToolContext) -> String {
        let own = entry.module.message(for: error)
        let tool = JSON.string(entry.tool.name)
        switch error {
        case let error as WriteConfirmationError:
            return error.message
        case let error as ToolError:
            return error.message
        case ICloudError.authenticationRejected:
            context.reportAuthFailure()
            context.logger.warn(
                "iCloud rejected the credentials", ["tool": tool, "area": .string(entry.module.name)])
            return own ?? "iCloud rejected the Apple ID or app-specific password. Check both and try again."
        case ICloudError.notFound(let message), ICloudError.refused(let message),
            ICloudError.changedSincePreview(let message), ICloudError.limitExceeded(let message):
            return own ?? message
        case ICloudError.unconfirmedWrite(let message):
            context.logger.error("write not confirmed", ["tool": tool])
            return own ?? message
        case ICloudError.unavailable(let upstream):
            context.logger.error(
                "tool failed",
                [
                    "tool": tool, "area": .string(entry.module.name),
                    "status": upstream.status.map { JSON($0) },
                    "code": upstream.code.map { JSON($0) },
                ])
            return own ?? "Could not reach iCloud. Try again in a moment."
        default:
            // An error the module has words for is one it expected.
            if let own { return own }
            context.logger.error(
                "tool crashed",
                ["tool": tool, "area": .string(entry.module.name), "error": ServerLogger.label(error)])
            return "The request failed unexpectedly. Try again in a moment."
        }
    }
}
