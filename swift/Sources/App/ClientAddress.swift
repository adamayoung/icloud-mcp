import Foundation

extension ServerConfig.TrustedProxy {
    /// The address limits are counted against and requests are logged under.
    ///
    /// Each proxy adds the address it was called from to the end of `X-Forwarded-For`, so the header is
    /// read from the end for as long as the address in hand is a proxy that is trusted. Anything
    /// further left was written by the caller and could be made up.
    func clientAddress(peer: String?, forwardedFor: String?) -> String {
        let forwarded = (forwardedFor ?? "").split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        let chain = [peer ?? "unknown"] + forwarded.filter { !$0.isEmpty }.reversed()
        let client = chain.enumerated().first { index, address in !trusts(address, at: index) }?.element
        return Self.strippingPort(client ?? chain[chain.count - 1])
    }

    private func trusts(_ address: String, at index: Int) -> Bool {
        switch self {
        case .hops(let count): index < count
        case .loopback:
            address == "::1" || address.hasPrefix("127.") || address.lowercased().hasPrefix("::ffff:127.")
        }
    }

    /// App Service writes `ip:port`, and the port changes with every connection. Without it, all of a
    /// client's requests count together.
    static func strippingPort(_ address: String) -> String {
        if let match = address.wholeMatch(of: /(\d{1,3}(?:\.\d{1,3}){3}):\d+/) { return String(match.1) }
        if let match = address.wholeMatch(of: /\[([^\]]+)\](?::\d+)?/) { return String(match.1) }
        return address
    }
}
