import DAVKit
import DAVTestSupport
import Foundation

@testable import ICloudContacts

extension FakeAddressBook {
    /// A client of this address book that saves at a fixed time with a fixed UID.
    func contacts() throws -> CardDAVContacts {
        CardDAVContacts(
            dav: DAVClient(service: .contacts, credentials: try FakeICloud.credentials(), transport: iCloud),
            now: { Date(timeIntervalSince1970: 1_796_292_000) },
            newUID: { "NEW-UID" }
        )
    }
}
