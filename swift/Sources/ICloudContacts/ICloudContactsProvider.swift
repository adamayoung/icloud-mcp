public import DAVKit
public import ICloudCore

/// The real contacts: iCloud over CardDAV. Make one for the life of the server; it holds no
/// credentials, and each reader or writer it makes is for one tool call.
public struct ICloudContactsProvider: ContactsProviding {
    private let endpoints: ICloudEndpoints
    private let transport: any DAVTransport
    private let userAgent: String
    private let advice: ContactsAdvice

    public init(
        endpoints: ICloudEndpoints = .production,
        transport: any DAVTransport,
        userAgent: String = "icloud-mcp",
        advice: ContactsAdvice = .plain
    ) {
        self.advice = advice
        self.endpoints = endpoints
        self.transport = transport
        self.userAgent = userAgent
    }

    public func reader(for credentials: AppleCredentials) -> any ContactsReading {
        client(for: credentials)
    }

    public func writer(for credentials: AppleCredentials) -> any ContactsWriting {
        client(for: credentials)
    }

    private func client(for credentials: AppleCredentials) -> CardDAVContacts {
        CardDAVContacts(
            dav: DAVClient(
                service: .contacts,
                credentials: credentials,
                endpoints: endpoints,
                transport: transport,
                userAgent: userAgent
            ),
            advice: advice
        )
    }
}
