import Foundation
import Testing
import TestSupport

/// The mail rules, held by reading the source. When one of these fails, keep the rule and change
/// the code: do not loosen the pattern.
struct MailSafetyTests {
    /// Every Swift file of the mail modules, with comments removed.
    private static func sources() throws -> [(name: String, code: String)] {
        var found: [(String, String)] = []
        for module in ["ICloudMail", "MailTools"] {
            let directory = RepoPaths.package.appending(path: "Sources/\(module)")
            guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
            else {
                continue
            }
            for case let file as URL in files where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { line in line.replacing(/\s*\/\/.*$/, with: "") }
                    .joined(separator: "\n")
                found.append((file.lastPathComponent, code))
            }
        }
        return found
    }

    @Test func thereAreSourcesToCheck() throws {
        let names = try Self.sources().map(\.name)
        #expect(names.contains("IMAPSession.swift"))
        #expect(names.contains("MailWriter.swift"))
    }

    @Test func mailIsNeverSent() throws {
        for (name, code) in try Self.sources() {
            #expect(
                !code.contains(/(?i)smtp|submission|\bMAIL FROM\b|\bRCPT TO\b|sendmail/),
                "\(name) mentions sending mail")
        }
        // No package that can send mail is a dependency either.
        let manifest = try String(
            contentsOf: RepoPaths.package.appending(path: "Package.swift"), encoding: .utf8)
        let declared = manifest.split(separator: "\n").map { $0.replacing(/\s*\/\/.*$/, with: "") }.joined(
            separator: "\n")
        #expect(!declared.contains(/(?i)smtp|swiftmail|swift-mail/))
    }

    @Test func onlyTheMoveFallbackExpunges() throws {
        for (name, code) in try Self.sources() {
            let expunges = code.matches(of: /(?i)expunge\(/).count
            let deleted = code.matches(of: /\.deleted\b/).count
            if name == "IMAPSession.swift" {
                // One UID EXPUNGE, and `\Deleted` set once and taken off once, all in removeCopied.
                #expect(expunges == 1)
                #expect(deleted == 2)
                let start = try #require(code.range(of: "func removeCopied(uid: UInt32)"))
                let end = try #require(code.range(of: "func appendDraft"))
                let body = code[start.upperBound..<end.lowerBound]
                #expect(body.matches(of: /\.uidExpunge\(/).count == 1)
                #expect(body.matches(of: /\.deleted\b/).count == 2)
                #expect(body.contains("UIDPLUS"))
            } else {
                #expect(expunges == 0, "\(name) expunges")
                #expect(deleted == 0, "\(name) sets \\Deleted")
            }
            // Never the plain EXPUNGE or CLOSE, which remove every marked message, and never a
            // command that deletes or renames a folder.
            #expect(
                !code.contains(
                    /Command\.expunge|run\(\.expunge|run\(\.close|\.delete\(|\.rename\(|\.create\(/),
                "\(name)")
            #expect(!code.contains(/(?i)\\\\Deleted/), "\(name) names \\Deleted")
        }
    }

    @Test func readsNeverMarkAsRead() throws {
        for (name, code) in try Self.sources() {
            #expect(!code.contains(/peek:\s*false/), "\(name) fetches a body without PEEK")
            #expect(
                !code.contains(/\.rfc822\b|\.rfc822Text\b|\.binary\(/),
                "\(name) uses a fetch item that sets \\Seen")
        }
        // The read-only view of a session cannot reach a command that changes anything.
        let session = try #require(try Self.sources().first { $0.name == "IMAPSession.swift" }).code
        let start = try #require(session.range(of: "struct ReadOnlyIMAPSession"))
        let readOnly = session[start.lowerBound...]
        #expect(!readOnly.contains(/select|store|move|copy|removeCopied|appendDraft/))
        #expect(readOnly.contains("IMAPReadClient"))
        #expect(!readOnly.contains("IMAPWriteClient"))
    }

    @Test func onlySeenAndFlaggedCanBeSet() throws {
        let session = try #require(try Self.sources().first { $0.name == "IMAPSession.swift" }).code
        let start = try #require(session.range(of: "func store(_ flag: SettableMailFlag"))
        let end = try #require(session.range(of: "func move(uid:"))
        let body = session[start.upperBound..<end.lowerBound]
        #expect(body.contains("case .seen: wire = .seen"))
        #expect(body.contains("case .flagged: wire = .flagged"))
        // One in store and two in removeCopied (mark, and unmark when the removal is refused).
        #expect(session.matches(of: /\.uidStore\(/).count == 3)
        #expect(session.matches(of: /\.store\(/).count == 0)
    }

    @Test func nothingIsLoggedOrPrinted() throws {
        for (name, code) in try Self.sources() {
            #expect(!code.contains(/\bprint\(|debugPrint\(|NSLog\(|import Logging|os_log/), "\(name) logs")
            // The password is read in exactly one place: the LOGIN command.
            let reads = code.matches(of: /\.appPassword\b/).count
            #expect(reads == (name == "IMAPSession.swift" ? 1 : 0), "\(name) reads the password")
        }
    }
}
