import AccountTools
import CalendarTools
import ContactsTools
import DAVKit
import Foundation
import ICloudCalendar
import ICloudContacts
import ICloudCore
import ICloudMail
import MCPToolKit
import MailTools
import OAuthServer

/// Every tool area the server has, in the order clients list them.
///
/// This is the one place that joins the tools to iCloud. The areas share the transport, which holds no
/// credentials; each tool call still makes its own client with its own.
func toolModules(endpoints: ICloudEndpoints, transport: any DAVTransport) -> [any ToolModule] {
    let userAgent = "\(App.name)/\(ServerVersion.current)"
    let mail = ICloudMailConnector(endpoints: endpoints, advice: .tools)
    let calendar = ICloudCalendarProvider(
        endpoints: endpoints, transport: transport, userAgent: userAgent,
        productID: "-//\(App.name)//\(ServerVersion.current)//EN", advice: .tools)
    let contacts = ICloudContactsProvider(
        endpoints: endpoints, transport: transport, userAgent: userAgent, advice: .tools)
    return [
        MailTools(mail: mail),
        CalendarTools(calendar: calendar),
        ContactsTools(contacts: contacts),
        AccountTools(mail: mail, calendar: calendar, contacts: contacts),
    ]
}

/// How the sign-in page checks a password: by logging in to iCloud Mail and out again.
struct MailLoginCheck: CredentialVerifying {
    let mail: any MailConnecting

    func verify(_ credentials: AppleCredentials) async throws -> CredentialVerdict {
        do {
            try await mail.verifyLogin(credentials)
            return .ok
        } catch ICloudError.authenticationRejected {
            return .rejected
        }
    }
}

extension ICloudEndpoints {
    /// The real iCloud. A debug build uses a test server instead when `ICLOUD_DAV_URL` is set; a release
    /// build has no code that reads it, so a deployed server can't be pointed anywhere else.
    static func forServer(environment: [String: String]) -> ICloudEndpoints {
        #if DEBUG
            if let url = environment["ICLOUD_DAV_URL"].flatMap(URL.init(string:)) {
                return .testing(dav: url)
            }
        #endif
        return .production
    }
}
