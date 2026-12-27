import AttachmentContent
import Foundation
import ICloudCore
import ICloudMail
import JSONKit
import MCPToolKit
import Synchronization
import Testing
import ToolTestSupport

@testable import MailTools

@Suite struct MailToolListingTests {
    static let names = [
        "mail_mark_read", "mail_flag_message", "mail_move_message", "mail_archive_message",
        "mail_trash_message",
        "mail_create_draft", "mail_create_reply_draft", "mail_delete_draft", "mail_list_folders",
        "mail_search_messages", "mail_search_all_folders", "mail_list_unread", "mail_read_message",
        "mail_get_attachments", "mail_read_attachment",
    ]

    @Test(arguments: names)
    func isListedAsTheTypeScriptServerListsIt(name: String) throws {
        let registry = ToolRegistry([MailTools(mail: FakeMail())])
        let tool = try #require(registry.tools.first { $0.name == name })
        #expect(.object(tool.listing) == (try GoldenTools.listing(of: name)))
    }
}

private struct Setup {
    let mail = FakeMail()
    let tester: ToolTester

    init() { tester = ToolTester(MailTools(mail: mail)) }

    func call(_ name: String, _ arguments: JSONObject = [:]) async throws -> ToolOutput {
        try await tester.call(name, arguments)
    }
}

extension ToolOutput {
    fileprivate var text: String {
        if case .text(let text) = content.first { text } else { "" }
    }

    fileprivate var preview: JSON? { structured?["preview"] }
}

@Suite struct MailReadToolTests {
    @Test func listsFolders() async throws {
        let output = try await Setup().call("mail_list_folders")
        let inbox = output.structured?["folders"]?.arrayValue?.first { $0["path"] == "INBOX" }
        #expect(
            inbox == [
                "path": "INBOX", "name": "INBOX", "delimiter": "/", "specialUse": "\\Inbox",
                "subscribed": true,
                "selectable": true, "messages": 1, "unseen": 1,
            ])
    }

    @Test func searchesTheInboxByDefault() async throws {
        let output = try await Setup().call("mail_search_messages")
        #expect(output.structured?["folder"] == "INBOX")
        #expect(output.structured?["limit"] == 25)
        #expect(output.structured?["nextOffset"] == .null)
        #expect(
            output.structured?["messages"]?[0] == [
                "uid": 7, "subject": "Lunch?",
                "from": [["name": "Ada Example", "address": "ada@example.com"]],
                "to": [["name": .null, "address": "me@icloud.com"]], "date": "2026-12-01T10:00:00.000Z",
                "seen": false, "flagged": false, "answered": false, "hasAttachments": false, "size": 1200,
                "messageId": "<lunch@example.com>",
            ])
    }

    @Test func readsAMessageAndItsAttachmentList() async throws {
        let setup = Setup()
        let message = try await setup.call(
            "mail_read_message", ["folder": "INBOX", "uid": 7, "maxBodyChars": 100])
        #expect(message.structured?["body"] == "Original text")
        #expect(message.structured?["bodyFormat"] == "text/plain")
        #expect(message.structured?["folder"] == "INBOX")
        #expect(message.structured?["cc"] == [["name": .null, "address": "sam@example.com"]])
        let attachments = try await setup.call("mail_get_attachments", ["folder": "INBOX", "uid": 7])
        #expect(
            attachments.structured == [
                "folder": "INBOX", "uid": 7,
                "attachments": [
                    [
                        "part": "2", "filename": "menu.pdf", "mimeType": "application/pdf", "size": 2048,
                        "disposition": "attachment", "contentId": .null,
                    ]
                ],
            ])
        // Reading changed nothing.
        #expect(setup.mail.changes.isEmpty)
    }

    @Test func searchesAllFolders() async throws {
        let output = try await Setup().call(
            "mail_search_all_folders", ["subject": "Lunch", "timeBudgetSeconds": 5])
        #expect(output.structured?["total"] == 1)
        #expect(output.structured?["messages"]?[0]?["folder"] == "INBOX")
        #expect(output.structured?["complete"] == true)
        #expect(output.structured?["elapsedMs"] == 12)
        #expect(output.structured?["foldersNotSearched"] == ["count": 0, "topLevel": []])
        #expect(output.structured?["note"] == nil)
    }

    @Test func saysWhenAFolderOrMessageIsMissing() async throws {
        let setup = Setup()
        let folder = try await setup.call("mail_search_messages", ["folder": "Nope"])
        #expect(folder.isError)
        #expect(folder.text == "That folder does not exist. Use mail_list_folders to see valid paths.")
        let message = try await setup.call("mail_read_message", ["folder": "INBOX", "uid": 99])
        #expect(message.isError)
        #expect(message.text == "No message with UID 99 in \"INBOX\"")
    }

    @Test(
        arguments: [
            ["folder": ""], ["limit": 0], ["limit": 101], ["since": "2026-02-30"], ["since": "yesterday"],
            ["offset": -1], ["from": ""],
        ] as [JSONObject])
    func checksSearchArguments(arguments: JSONObject) async throws {
        let setup = Setup()
        let output = try await setup.call("mail_search_messages", arguments)
        #expect(output.isError)
        #expect(setup.mail.state.withLock { $0.sessions } == 0)
    }

    @Test func reportsRejectedCredentialsWithoutLoggingThem() async throws {
        let setup = Setup()
        setup.mail.state.withLock { $0.failure = .authenticationRejected }
        for name in ["mail_list_folders", "mail_search_all_folders", "mail_trash_message"] {
            let arguments: JSONObject = name == "mail_trash_message" ? ["folder": "INBOX", "uid": 7] : [:]
            let output = try await setup.call(name, arguments)
            #expect(output.isError)
            #expect(
                output.text
                    == "iCloud rejected the Apple ID or app-specific password. Check both and try again.")
            #expect(!output.text.contains(ToolTester.appPassword))
        }
        #expect(setup.tester.authFailures == 3)
        #expect(!setup.tester.logHoldsCredentials)
    }

    @Test func saysWhenICloudCannotBeReachedOrRefusesASearch() async throws {
        let setup = Setup()
        setup.mail.state.withLock { $0.failure = .unavailable(.init(code: "TIMEOUT")) }
        let down = try await setup.call("mail_list_folders")
        #expect(down.text == "Could not reach iCloud Mail. Try again in a moment.")
        setup.mail.state.withLock { $0.failure = .unavailable(.init(code: "SEARCH_REFUSED")) }
        let refused = try await setup.call("mail_search_messages")
        #expect(
            refused.text.hasPrefix(
                "iCloud refused the mail search, so there may be messages that are not shown."))
        #expect(setup.tester.authFailures == 0)
        #expect(!setup.tester.logHoldsCredentials)
    }
}

@Suite struct MailAttachmentToolTests {
    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])

    @Test func showsTextInTheCharsetTheSenderNamed() async throws {
        let setup = Setup()
        setup.mail.state.withLock {
            $0.attachments["2"] = Data([0x43, 0x61, 0x66, 0xE9, 0x20, 0x6D, 0x65, 0x6E, 0x75])
        }
        let output = try await setup.call(
            "mail_read_attachment", ["folder": "INBOX", "uid": 7, "part": "2", "maxChars": 100])
        #expect(!output.isError)
        #expect(output.content.count == 2)
        #expect(
            try JSON(parsing: output.text) == [
                "folder": "INBOX", "uid": 7, "part": "2", "filename": "notes.txt", "mimeType": "text/plain",
                "size": 9,
                "format": "text", "characters": 9, "truncated": false,
            ])
        #expect(output.content.last == .text("Café menu"))
        #expect(setup.mail.changes.isEmpty)
    }

    @Test func showsAnImageAsAnImage() async throws {
        let setup = Setup()
        setup.mail.state.withLock { $0.attachments["1.2"] = Self.png }
        let output = try await setup.call(
            "mail_read_attachment", ["folder": "INBOX", "uid": 7, "part": "1.2"])
        #expect(try JSON(parsing: output.text)["format"] == "image")
        #expect(try JSON(parsing: output.text)["mimeType"] == "image/png")
        #expect(output.content.last == .image(Self.png, mimeType: "image/png"))
    }

    @Test func saysWhatCannotBeShown() async throws {
        let setup = Setup()
        // An image over the size a model can be shown.
        let big = Self.png + Data(count: AttachmentLimits.maxImageBytes)
        setup.mail.state.withLock { $0.attachments["2"] = big }
        let image = try await setup.call("mail_read_attachment", ["folder": "INBOX", "uid": 7, "part": "2"])
        #expect(image.isError)
        #expect(image.text.hasPrefix("The image is "))
        let missing = try await setup.call(
            "mail_read_attachment", ["folder": "INBOX", "uid": 7, "part": "9"])
        #expect(
            missing.text
                == "Message 7 has no attachment with part \"9\". Use mail_get_attachments to list them.")
        for part: JSON in ["", "a", "1..2", "1.23456", "../1"] {
            #expect(
                try await setup.call("mail_read_attachment", ["folder": "INBOX", "uid": 7, "part": part])
                    .isError)
        }
    }

    @Test func aServerWithoutAPDFReaderGivesTheGenericAnswer() async throws {
        struct NoReader: AttachmentConverting {
            func convert(_ data: Data, from source: AttachmentSource, maxCharacters: Int) async throws
                -> ConvertedAttachment
            { throw PDFReaderMissing() }
        }
        let mail = FakeMail()
        mail.state.withLock { $0.attachments["2"] = Data("%PDF-1.7".utf8) }
        let tester = ToolTester(MailTools(mail: mail, attachments: NoReader()))
        let output = try await tester.call(
            "mail_read_attachment", ["folder": "INBOX", "uid": 7, "part": "2"])
        #expect(output.isError)
        #expect(!tester.logged.isEmpty)
        #expect(!tester.logHoldsCredentials)
    }
}

@Suite struct MailWriteToolTests {
    @Test func theFirstCallOnlyPreviewsAndTheTokenCommitsOnce() async throws {
        let setup = Setup()
        let arguments: JSONObject = ["folder": "INBOX", "uid": 7]
        let preview = try await setup.call("mail_mark_read", arguments)
        #expect(preview.structured?["status"] == "preview")
        #expect(
            preview.preview == [
                "action": "Mark as read",
                "message": [
                    "folder": "INBOX", "uid": 7, "uidValidity": "5", "subject": "Lunch?",
                    "from": [["name": "Ada Example", "address": "ada@example.com"]],
                    "date": "2026-12-01T10:00:00.000Z",
                ],
                "read": ["from": false, "to": true], "alreadyDone": false,
            ])
        #expect(setup.mail.changes.isEmpty)

        var confirmed = arguments
        confirmed["confirmToken"] = preview.structured?["confirmToken"]
        let done = try await setup.call("mail_mark_read", confirmed)
        #expect(done.structured?["status"] == "done")
        #expect(done.structured?["read"] == true)
        #expect(setup.mail.changes == ["flag \\Seen true INBOX/7"])

        let again = try await setup.call("mail_mark_read", confirmed)
        // The message is read now, so the used token gets a new preview and nothing more is done.
        #expect(again.structured?["status"] != "done")
        #expect(setup.mail.changes.count == 1)
    }

    @Test func aTokenForOtherArgumentsOrAnotherToolChangesNothing() async throws {
        let setup = Setup()
        let preview = try await setup.call("mail_mark_read", ["folder": "INBOX", "uid": 7])
        let token = preview.structured?["confirmToken"]
        let other = try await setup.call(
            "mail_mark_read", ["folder": "INBOX", "uid": 7, "read": false, "confirmToken": token])
        #expect(other.structured?["status"] == "changed")
        let wrongTool = try await setup.call(
            "mail_flag_message", ["folder": "INBOX", "uid": 7, "confirmToken": token])
        #expect(wrongTool.isError)
        #expect(setup.mail.changes.isEmpty)
    }

    @Test func aMessageChangedSinceThePreviewGetsANewPreview() async throws {
        let setup = Setup()
        let arguments: JSONObject = ["folder": "INBOX", "uid": 7]
        let preview = try await setup.call("mail_flag_message", arguments)
        setup.mail.state.withLock { $0.mail["INBOX"]?[0].summary.flagged = true }
        var confirmed = arguments
        confirmed["confirmToken"] = preview.structured?["confirmToken"]
        let output = try await setup.call("mail_flag_message", confirmed)
        #expect(output.structured?["status"] == "changed")
        #expect(output.preview?["alreadyDone"] == true)
        #expect(setup.mail.changes.isEmpty)
    }

    @Test func trashMovesToDeletedMessagesAndTheAuditHoldsLabelsOnly() async throws {
        let setup = Setup()
        let (preview, done) = try await setup.tester.confirm(
            "mail_trash_message", ["folder": "INBOX", "uid": 7])
        #expect(preview.preview?["action"] == "Move to Trash")
        #expect(preview.preview?["to"] == "Deleted Messages")
        #expect(preview.preview?["toUidValidity"] == "5")
        #expect(done.structured?["movedTo"] == ["folder": "Deleted Messages", "uid": 101])
        #expect(setup.mail.changes == ["move INBOX/7 Deleted Messages"])
        // Still there: moved, not deleted.
        #expect(setup.mail.state.withLock { $0.mail["Deleted Messages"]?.count } == 1)

        let audit = try #require(setup.tester.audits.first)
        #expect(audit["tool"] == "mail_trash_message")
        #expect(audit["subject"] == "Lunch?" || audit["target"]?["subject"] == "Lunch?")
        let line = try #require(setup.tester.logged.first { $0.contains("\"audit\"") })
        #expect(!line.contains("ada@example.com"))
        #expect(!line.contains("Original text"))
        #expect(!setup.tester.logHoldsCredentials)
    }

    @Test func archiveAndMoveGoWhereTheySay() async throws {
        let setup = Setup()
        let (_, archived) = try await setup.tester.confirm(
            "mail_archive_message", ["folder": "INBOX", "uid": 7])
        #expect(archived.structured?["movedTo"]?["folder"] == "Archive")
        let (_, moved) = try await setup.tester.confirm(
            "mail_move_message", ["folder": "Archive", "uid": 101, "to": "INBOX"])
        #expect(moved.structured?["movedTo"]?["folder"] == "INBOX")
        let same = try await setup.call("mail_move_message", ["folder": "INBOX", "uid": 102, "to": "INBOX"])
        #expect(same.text == "The message is already in \"INBOX\".")
        let missing = try await setup.call(
            "mail_move_message", ["folder": "INBOX", "uid": 102, "to": "Nowhere"])
        #expect(missing.isError)
        #expect(setup.mail.changes.count == 2)
    }

    @Test func savesADraftAndSendsNothing() async throws {
        let setup = Setup()
        let arguments: JSONObject = ["to": ["alex@example.com"], "subject": "Hello", "body": "Secret plans"]
        let (preview, done) = try await setup.tester.confirm("mail_create_draft", arguments)
        #expect(preview.preview?["action"] == "Save draft (not sent)")
        #expect(preview.preview?["folder"] == "Drafts")
        #expect(
            preview.preview?["draft"] == [
                "from": .string(ToolTester.appleID), "to": ["alex@example.com"], "cc": [], "bcc": [],
                "subject": "Hello", "body": "Secret plans", "inReplyTo": .null, "references": [],
            ])
        #expect(done.structured?["savedTo"] == ["folder": "Drafts", "uid": 101])
        #expect(setup.mail.changes == ["draft Drafts to=alex@example.com"])
        let line = try #require(setup.tester.logged.first { $0.contains("\"audit\"") })
        #expect(line.contains("\"recipients\":1"))
        #expect(!line.contains("alex@example.com"))
        #expect(!line.contains("Secret plans"))
    }

    @Test(
        arguments: [
            ["body": "x", "to": ["not an address"]], ["body": "x", "subject": "two\nlines"],
            ["to": ["alex@example.com"]],
        ] as [JSONObject])
    func checksDraftArguments(arguments: JSONObject) async throws {
        let setup = Setup()
        #expect(try await setup.call("mail_create_draft", arguments).isError)
        #expect(setup.mail.state.withLock { $0.sessions } == 0)
    }

    @Test func buildsAThreadedReplyWithTheOriginalQuoted() async throws {
        let setup = Setup()
        let preview = try await setup.call(
            "mail_create_reply_draft", ["folder": "INBOX", "uid": 7, "body": "Yes!\n\n", "replyAll": true])
        let draft = preview.preview?["draft"]
        #expect(draft?["to"] == ["ada@example.com"])
        #expect(draft?["cc"] == ["sam@example.com"])
        #expect(draft?["subject"] == "Re: Lunch?")
        #expect(draft?["inReplyTo"] == "<lunch@example.com>")
        #expect(draft?["references"] == ["<first@example.com>", "<lunch@example.com>"])
        #expect(
            draft?["body"] == "Yes!\n\nOn 1 Dec 2026 at 10:00 UTC, Ada Example wrote:\n\n> Original text\n")
        #expect(preview.preview?["replyingTo"]?["uid"] == 7)
        #expect(setup.mail.changes.isEmpty)
    }

    @Test func onlyDraftsCanBeDeletedAndTheyGoToTrash() async throws {
        let setup = Setup()
        setup.mail.state.withLock { state in
            var note = state.mail["INBOX"]?[0]
            note?.summary.uid = 3
            state.mail["Drafts"] = [note].compactMap { $0 }
        }
        let refused = try await setup.call("mail_delete_draft", ["uid": 3])
        #expect(refused.isError)
        #expect(refused.text.contains("is not marked as a draft"))
        setup.mail.state.withLock { $0.mail["Drafts"]?[0].draft = true }
        let (preview, done) = try await setup.tester.confirm("mail_delete_draft", ["uid": 3])
        #expect(preview.preview?["action"] == "Delete draft (move to Trash)")
        #expect(done.structured?["movedTo"]?["folder"] == "Deleted Messages")
        #expect(setup.mail.changes == ["move Drafts/3 Deleted Messages"])
    }
}

@Suite struct ReplyDraftTests {
    @Test func subjectsAndReferences() {
        #expect(ReplyDraft.subject("Hello") == "Re: Hello")
        #expect(ReplyDraft.subject(" RE: Hello ") == "RE: Hello")
        #expect(ReplyDraft.subject(nil) == "Re:")
        #expect(ReplyDraft.references("<a@x> junk <b@x>", parent: "<c@x>") == ["<a@x>", "<b@x>", "<c@x>"])
        #expect(ReplyDraft.references("<a@x>", parent: "<a@x>") == ["<a@x>"])
        let many = (1...30).map { "<m\($0)@x>" }.joined(separator: " ")
        #expect(ReplyDraft.references(many, parent: nil).count == 20)
        #expect(ReplyDraft.references(many, parent: nil).last == "<m30@x>")
    }

    @Test func quotesTheOriginal() {
        #expect(
            ReplyDraft.quote("Hi  \n", date: nil, from: nil, body: "one\n\ntwo")
                == "Hi\n\nsomeone wrote:\n\n> one\n>\n> two\n")
        #expect(ReplyDraft.readable(Date(timeIntervalSince1970: 1_788_244_200)) == "1 Sept 2026 at 06:30 UTC")
    }
}
