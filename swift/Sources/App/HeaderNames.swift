import HTTPTypes

extension HTTPField.Name {
    static let xForwardedFor = named("X-Forwarded-For")
    static let mcpProtocolVersion = named("MCP-Protocol-Version")

    /// A header this code names itself, so an invalid one is a mistake in the code.
    static func named(_ name: String) -> Self {
        guard let known = Self(name) else { preconditionFailure("Not a header name: \(name)") }
        return known
    }
}
