import Foundation
import ICloudCore
import MCPToolKit

/// Every tool area the server has, in the order clients list them: mail, calendar, contacts, account.
/// Add an area here once its iCloud module is implemented.
func toolModules(endpoints: ICloudEndpoints) -> [any ToolModule] {
    []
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
