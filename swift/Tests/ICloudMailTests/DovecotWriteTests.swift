import Foundation
import ICloudCore
import Testing

@testable import ICloudMail

private let message = """
    From: ada@example.com
    To: you@icloud.com
    Subject: Keep me
    Date: Tue, 01 Dec 2026 10:00:00 +0000
    Message-ID: <keep@example.com>

    Body.

    """

/// The write tools against a real IMAP server that, like iCloud, has no MOVE.
@Suite(.enabled(if: Dovecot.isRunning, "Needs scripts/mail-test-server.sh start"))
struct DovecotWriteTests {
    @Test func setsAndClearsReadAndFlagged() async throws {
        let account = try Dovecot.newAccount()
        let raw = try Dovecot.raw(account)
        let uid = try raw.append(message)
        let other = try raw.append(message)
        let connector = Dovecot.connector()

        try await connector.withWriteSession(account) { session in
            let ref = try await session.messageRef(in: "INBOX", uid: uid)
            #expect(!ref.seen && !ref.flagged)
            try await session.setFlag(.seen, on: true, for: ref)
            try await session.setFlag(.flagged, on: true, for: ref)
        }
        #expect(try raw.flags(of: uid, in: "INBOX").subtracting(["\\Recent"]) == ["\\Seen", "\\Flagged"])
        // Only the one message was touched.
        #expect(try raw.flags(of: other, in: "INBOX").subtracting(["\\Recent"]).isEmpty)

        try await connector.withWriteSession(account) { session in
            let ref = try await session.messageRef(in: "INBOX", uid: uid)
            #expect(ref.seen && ref.flagged)
            try await session.setFlag(.seen, on: false, for: ref)
            try await session.setFlag(.flagged, on: false, for: ref)
        }
        #expect(try raw.flags(of: uid, in: "INBOX").subtracting(["\\Recent"]).isEmpty)
    }

    @Test func movesByCopyThenRemovingOnlyThatMessage() async throws {
        let account = try Dovecot.newAccount()
        let raw = try Dovecot.raw(account)
        try raw.command("CREATE \"Deleted Messages\"")
        let stays = try raw.append(message)
        let moves = try raw.append(message)
        // Someone else's delete mark: a plain EXPUNGE would take this message too.
        let marked = try raw.append(message, flags: "\\Deleted")

        let result = try await Dovecot.connector().withWriteSession(account) { session in
            let trash = try await session.path(of: .trash)
            #expect(trash == "Deleted Messages")
            return try await session.move(try await session.messageRef(in: "INBOX", uid: moves), to: trash)
        }
        #expect(result.folder == "Deleted Messages")
        let newUID = try #require(result.uid)
        #expect(try raw.uids(in: "Deleted Messages") == [newUID])
        #expect(try raw.uids(in: "INBOX") == [stays, marked])
        // Moving to Trash is not deleting: the copy there is not marked for removal.
        #expect(try raw.flags(of: newUID, in: "Deleted Messages").contains("\\Deleted") == false)
    }

    @Test func refusesAMoveWhenTheFolderWasRebuilt() async throws {
        let account = try Dovecot.newAccount()
        let raw = try Dovecot.raw(account)
        try raw.command("CREATE Archive")
        let uid = try raw.append(message)
        let connector = Dovecot.connector()
        var ref = try await connector.withWriteSession(account) {
            try await $0.messageRef(in: "INBOX", uid: uid)
        }
        ref.uidValidity &+= 1
        let stale = ref
        await #expect(throws: ICloudError.self) {
            try await connector.withWriteSession(account) { try await $0.move(stale, to: "Archive") }
        }
        #expect(try raw.uids(in: "INBOX") == [uid])
        #expect(try raw.uids(in: "Archive").isEmpty)

        // A destination that does not exist: nothing is removed.
        let fresh = try await connector.withWriteSession(account) {
            try await $0.messageRef(in: "INBOX", uid: uid)
        }
        await #expect(throws: ICloudError.self) {
            try await connector.withWriteSession(account) { try await $0.move(fresh, to: "Nowhere") }
        }
        #expect(try raw.uids(in: "INBOX") == [uid])
    }

    @Test func savesADraftAndNothingIsSent() async throws {
        let account = try Dovecot.newAccount()
        let raw = try Dovecot.raw(account)
        try raw.command("CREATE Drafts")
        let draft = MailDraft(
            from: "you@icloud.com", to: ["alex@example.com"], cc: [], bcc: [], subject: "Héllo draft",
            body: "Line one\nLine two ✓", inReplyTo: nil, references: [])
        let connector = Dovecot.connector()
        let saved = try await connector.withWriteSession(account) { session in
            try await session.saveDraft(draft, in: try await session.path(of: .drafts))
        }
        #expect(saved.folder == "Drafts")
        let uid = try #require(saved.uid)
        #expect(try raw.flags(of: uid, in: "Drafts").subtracting(["\\Recent"]) == ["\\Draft", "\\Seen"])

        let read = try await connector.withReadSession(account) {
            try await $0.message(in: "Drafts", uid: uid, maxBodyCharacters: 1000)
        }
        #expect(read.summary.subject == "Héllo draft")
        #expect(read.summary.to == [MailAddress(name: nil, address: "alex@example.com")])
        #expect(read.body == "Line one\nLine two ✓")
        // The only copy is the draft: the inbox is still empty.
        #expect(try raw.uids(in: "INBOX").isEmpty)
    }
}
