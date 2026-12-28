import Foundation
import ICloudCore
import Testing

@testable import ICloudMail

private let plain = """
    From: Ada Example <ada@example.com>
    To: you@icloud.com
    Subject: =?UTF-8?B?SGVsbG8g4pyT?=
    Date: Tue, 01 Dec 2026 10:00:00 +0000
    Message-ID: <one@example.com>
    MIME-Version: 1.0
    Content-Type: text/plain; charset=utf-8

    First line.
    Second line.

    """

private let withAttachment = """
    From: bob@example.com
    To: you@icloud.com
    Subject: Report
    Date: Wed, 02 Dec 2026 09:30:00 +0100
    Message-ID: <two@example.com>
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary="b1"

    --b1
    Content-Type: text/html; charset=iso-8859-1
    Content-Transfer-Encoding: quoted-printable

    <p>Caf=E9 <b>report</b></p>
    --b1
    Content-Type: application/octet-stream; name="data.bin"
    Content-Disposition: attachment; filename="data.bin"
    Content-Transfer-Encoding: base64

    AAECAwQFBgcICQ==
    --b1--

    """

private let withEncodedNames = """
    From: bob@example.com
    To: you@icloud.com
    Subject: Files
    Date: Thu, 03 Dec 2026 09:30:00 +0000
    Message-ID: <three@example.com>
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary="b2"

    --b2
    Content-Type: text/plain; charset=utf-8

    See attached.
    --b2
    Content-Type: application/pdf
    Content-Disposition: attachment; filename*=utf-8''caf%C3%A9%20menu.pdf
    Content-Transfer-Encoding: base64

    AAEC
    --b2
    Content-Type: text/plain; charset=utf-8
    Content-Disposition: inline;
     filename*0*=utf-8''r%C3%A9sum%C3%A9;
     filename*1=" final.txt"

    Attached text.
    --b2
    Content-Type: image/png; name="=?UTF-8?B?4pyT?=.png"
    Content-Disposition: attachment
    Content-Transfer-Encoding: base64

    AAEC
    --b2--

    """

/// The read tools against a real IMAP server, through the public API.
@Suite(.enabled(if: Dovecot.isRunning, "Needs scripts/mail-test-server.sh start"))
struct DovecotReadTests {
    @Test func rejectedPasswordIsAnAuthenticationFailure() async throws {
        let wrong = try AppleCredentials(appleID: "you@icloud.com", appPassword: "not-the-password")
        await #expect(throws: ICloudError.authenticationRejected) {
            try await Dovecot.connector().verifyLogin(wrong)
        }
        try await Dovecot.connector().verifyLogin(Dovecot.newAccount())
    }

    @Test func listsFoldersWithCounts() async throws {
        let account = try Dovecot.newAccount()
        let raw = try Dovecot.raw(account)
        try raw.command("CREATE \"Deleted Messages\"")
        try raw.command("CREATE \"Work/Caf&AOk-\"")
        try raw.command("SUBSCRIBE \"Deleted Messages\"")
        try raw.append(plain)
        try raw.append(plain, flags: "\\Seen")

        let folders = try await Dovecot.connector().withReadSession(account) { try await $0.folders() }
        let inbox = try #require(folders.first { $0.path == "INBOX" })
        #expect(inbox.messages == 2)
        #expect(inbox.unseen == 1)
        #expect(inbox.specialUse == "\\Inbox")
        let trash = try #require(folders.first { $0.path == "Deleted Messages" })
        #expect(trash.specialUse == "\\Trash")
        #expect(trash.subscribed)
        let nested = try #require(folders.first { $0.path == "Work/Café" })
        #expect(nested.name == "Café")
        #expect(nested.delimiter == "/")
        #expect(!nested.subscribed)

        // The decoded name opens the folder it came from.
        let state = try await Dovecot.connector().withReadSession(account) {
            try await $0.mailboxState(of: "Work/Café")
        }
        #expect(state.messages == 0)
    }

    @Test func searchesAndReadsWithoutMarkingAsRead() async throws {
        let account = try Dovecot.newAccount()
        let raw = try Dovecot.raw(account)
        let first = try raw.append(plain)
        let second = try raw.append(withAttachment)

        let connector = Dovecot.connector()
        let page = try await connector.withReadSession(account) {
            try await $0.search(MailSearch(folder: "INBOX", limit: 10))
        }
        #expect(page.total == 2)
        #expect(page.messages.map(\.uid) == [second, first])
        let summary = try #require(page.messages.last)
        #expect(summary.subject == "Hello ✓")
        #expect(summary.from == [MailAddress(name: "Ada Example", address: "ada@example.com")])
        #expect(summary.messageID == "<one@example.com>")
        #expect(summary.date == Date(timeIntervalSince1970: 1_796_119_200))
        #expect(!summary.seen)
        #expect(page.messages.first?.hasAttachments == true)

        let bySubject = try await connector.withReadSession(account) {
            try await $0.search(MailSearch(folder: "INBOX", subject: "Report", limit: 10))
        }
        #expect(bySubject.messages.map(\.uid) == [second])
        let unicode = try await connector.withReadSession(account) {
            try await $0.search(MailSearch(folder: "INBOX", text: "Café", limit: 10))
        }
        #expect(unicode.messages.map(\.uid) == [second])

        let message = try await connector.withReadSession(account) {
            try await $0.message(in: "INBOX", uid: first, maxBodyCharacters: 1000)
        }
        #expect(message.bodyFormat == .plain)
        #expect(message.body == "First line.\nSecond line.")
        let html = try await connector.withReadSession(account) {
            try await $0.message(in: "INBOX", uid: second, maxBodyCharacters: 1000)
        }
        #expect(html.bodyFormat == .html)
        #expect(html.body.contains("Café"))
        #expect(html.attachments.map(\.filename) == ["data.bin"])

        let part = try #require(html.attachments.first?.part)
        let download = try await connector.withReadSession(account) {
            try await $0.downloadAttachment(in: "INBOX", uid: second, part: part, maxBytes: 1024)
        }
        #expect(download.data == Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9]))

        // Everything above read both messages in full. Neither is marked as read.
        #expect(try raw.flags(of: first, in: "INBOX").contains("\\Seen") == false)
        #expect(try raw.flags(of: second, in: "INBOX").contains("\\Seen") == false)
    }

    @Test func decodesAttachmentNamesHoweverTheyAreWritten() async throws {
        let account = try Dovecot.newAccount()
        let uid = try Dovecot.raw(account).append(withEncodedNames)
        let message = try await Dovecot.connector().withReadSession(account) {
            try await $0.message(in: "INBOX", uid: uid, maxBodyCharacters: 1000)
        }
        #expect(message.attachments.map(\.filename) == ["café menu.pdf", "résumé final.txt", "✓.png"])
        // A named text file is an attachment, not part of the body.
        #expect(message.body == "See attached.")
    }

    @Test func missingFolderAndMessageAreNotFound() async throws {
        let account = try Dovecot.newAccount()
        let connector = Dovecot.connector()
        await #expect(throws: ICloudError.self) {
            try await connector.withReadSession(account) {
                try await $0.search(MailSearch(folder: "Nope", limit: 5))
            }
        }
        do {
            _ = try await connector.withReadSession(account) {
                try await $0.message(in: "INBOX", uid: 99, maxBodyCharacters: 100)
            }
            Issue.record("expected an error")
        } catch let error as ICloudError {
            guard case .notFound = error else {
                Issue.record("expected notFound, got \(error)")
                return
            }
        }
    }

    @Test func searchesAllFoldersOverSeveralConnections() async throws {
        let account = try Dovecot.newAccount()
        let raw = try Dovecot.raw(account)
        for index in 1...20 {
            try raw.command("CREATE \"F\(index)\"")
            try raw.append(plain, to: "F\(index)")
        }
        try raw.append(withAttachment)
        let result = try await Dovecot.connector().searchAllFolders(
            AllFoldersSearch(subject: "Hello", limit: 50), credentials: account)
        #expect(result.total == 20)
        #expect(result.complete)
        #expect(Set(result.messages.map(\.folder)).count == 20)
    }

    @Test func diagnoseReportsEachStep() async throws {
        let diagnosis = await Dovecot.connector().diagnose(try Dovecot.newAccount())
        #expect(diagnosis.ok)
        #expect(diagnosis.authenticated)
        #expect(diagnosis.steps.map(\.step) == ["connect and log in", "list folders", "status INBOX"])
        #expect(diagnosis.server?.capabilities.contains("UIDPLUS") == true)
        #expect(diagnosis.server?.capabilities.contains("MOVE") == false)
        #expect(diagnosis.server?.name == "Dovecot")

        let wrong = try AppleCredentials(appleID: "you@icloud.com", appPassword: "nope")
        let rejected = await Dovecot.connector().diagnose(wrong)
        #expect(!rejected.ok)
        #expect(rejected.steps.first?.credentialsRejected == true)
        #expect(rejected.steps.count == 1)
    }
}
