import Foundation
import ICloudContacts
import TestSupport

/// The vCards both test suites read, as iCloud stores them.
enum Cards {
    /// An iPhone-style vCard 3.0 with Apple's grouped labels.
    static let jane = load("jane")
    /// A company card with no person's name.
    static let acme = load("acme")
    static let bob = load("bob")
    /// iCloud stores contact groups as vCards too.
    static let group = load("group")

    /// Bob's card with more lines before its UID.
    static func bob(adding lines: String...) -> String {
        bob.replacing("UID:", with: lines.map { $0 + "\r\n" }.joined() + "UID:")
    }

    private static func load(_ name: String) -> String {
        let file = RepoPaths.fixtures.appending(path: "vcard/\(name).vcf")
        guard let data = try? Data(contentsOf: file) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
