import Foundation
import ICloudCore
import Synchronization
import Testing

@testable import ICloudMail

struct MIMEDecodingTests {
    @Test func decodesTransferEncodings() {
        #expect(MIMEDecoding.transferDecoded(Data("SGVsbG8=".utf8), encoding: "BASE64") == Data("Hello".utf8))
        // Line breaks inside, and a download cut in the middle of a group.
        #expect(
            MIMEDecoding.transferDecoded(Data("SGVs\r\nbG8gd29y".utf8), encoding: "base64")
                == Data("Hello wor".utf8))
        #expect(
            MIMEDecoding.transferDecoded(Data("SGVsbG8gd2".utf8), encoding: "base64") == Data("Hello w".utf8))
        #expect(
            MIMEDecoding.transferDecoded(Data("Caf=C3=A9 =\r\nau lait".utf8), encoding: "quoted-printable")
                == Data("Café au lait".utf8))
        #expect(
            MIMEDecoding.transferDecoded(Data("a=ZZb".utf8), encoding: "Quoted-Printable")
                == Data("a=ZZb".utf8))
        #expect(MIMEDecoding.transferDecoded(Data("plain".utf8), encoding: "7bit") == Data("plain".utf8))
        #expect(MIMEDecoding.transferDecoded(Data("plain".utf8), encoding: nil) == Data("plain".utf8))
    }

    @Test func decodesEncodedWords() {
        #expect(MIMEDecoding.decodedWords("=?UTF-8?B?SGVsbG8g4pyT?=") == "Hello ✓")
        #expect(MIMEDecoding.decodedWords("=?iso-8859-1?Q?Caf=E9_au_lait?=") == "Café au lait")
        // Space between two encoded words is not part of the text; a word cut across two is joined.
        #expect(MIMEDecoding.decodedWords("=?UTF-8?B?4pw=?= =?UTF-8?B?kw==?=") == "✓")
        #expect(MIMEDecoding.decodedWords("Re: =?utf-8?q?caf=C3=A9?= today") == "Re: café today")
        #expect(MIMEDecoding.decodedWords("plain =?broken") == "plain =?broken")
    }

    @Test func unfoldsFlowedText() {
        #expect(MIMEDecoding.unflowed("one \r\ntwo\r\nthree", delSp: false) == "one two\nthree")
        #expect(MIMEDecoding.unflowed("one \r\ntwo", delSp: true) == "onetwo")
        // The signature separator ends with a space and is not a soft break.
        #expect(MIMEDecoding.unflowed("text\r\n-- \r\nname", delSp: false) == "text\n-- \nname")
    }

    @Test func decodesExtendedParameters() {
        let decoded = MIMEDecoding.decodedParameters([
            (name: "filename*0*", value: "UTF-8''caf%C3%A9"), (name: "filename*1", value: " menu.pdf"),
            (name: "name", value: "=?UTF-8?B?4pyT?=.txt"),
        ])
        #expect(decoded["filename"] == "café menu.pdf")
        #expect(decoded["name"] == "✓.txt")
    }
}

struct MessageLayoutTests {
    private func leaf(
        _ type: String, _ part: String?, disposition: String? = nil, name: String? = nil,
        charset: String? = nil
    ) -> IMAPBodyNode {
        var node = IMAPBodyNode(type: type, part: part)
        if let charset { node.parameters["charset"] = charset }
        node.disposition = disposition
        if let name { node.dispositionParameters["filename"] = name }
        return node
    }

    private func multipart(_ subtype: String, _ children: [IMAPBodyNode]) -> IMAPBodyNode {
        var node = IMAPBodyNode(type: "multipart/\(subtype)")
        node.children = children
        return node
    }

    @Test func usesPartOneForASinglePartMessage() {
        let layout = MessageLayout(leaf("text/plain", nil, charset: "utf-8"))
        #expect(layout.body.map { $0.plain.map(\.part) } == [["1"]])
        #expect(layout.body.first?.plain.first?.charset == "utf-8")
        #expect(layout.attachments.isEmpty)
    }

    @Test func handlesAMissingStructure() {
        let layout = MessageLayout(nil)
        #expect(layout.body.isEmpty && layout.attachments.isEmpty)
    }

    @Test func findsBothRenderingsAndTheAttachments() {
        let layout = MessageLayout(
            multipart(
                "mixed",
                [
                    multipart("alternative", [leaf("text/plain", "1.1"), leaf("text/html", "1.2")]),
                    leaf("application/pdf", "2", disposition: "attachment", name: "a.pdf"),
                ]))
        #expect(layout.body.count == 1)
        #expect(layout.body.first?.plain.map(\.part) == ["1.1"])
        #expect(layout.body.first?.html.map(\.part) == ["1.2"])
        #expect(layout.attachments.map(\.info.part) == ["2"])
        #expect(layout.attachments.first?.info.filename == "a.pdf")
        #expect(layout.attachments.first?.info.disposition == .attachment)
    }

    @Test func treatsAnHTMLRenderingSplitAroundAnAttachmentAsOneAlternative() {
        let layout = MessageLayout(
            multipart(
                "alternative",
                [
                    leaf("text/plain", "1"),
                    multipart(
                        "mixed",
                        [
                            leaf("text/html", "2.1"), leaf("application/pdf", "2.2", disposition: "inline"),
                            leaf("text/html", "2.3"), leaf("text/plain", "2.4"),
                        ]),
                ]))
        #expect(layout.body.count == 1)
        #expect(layout.body.first?.plain.map(\.part) == ["1"])
        #expect(layout.body.first?.html.map(\.part) == ["2.1", "2.3", "2.4"])
        #expect(layout.attachments.map(\.info.part) == ["2.2"])
    }

    @Test func reportsInlineImagesAndForwardedMessagesAsAttachments() {
        var embedded = leaf("message/rfc822", "2")
        // What is inside a forwarded message is not this message's body or attachment.
        embedded.children = [leaf("text/plain", "2.1")]
        let layout = MessageLayout(
            multipart(
                "mixed",
                [
                    multipart(
                        "related",
                        [leaf("text/html", "1.1"), leaf("image/png", "1.2", disposition: "inline")]),
                    embedded,
                ]))
        #expect(layout.body.map { $0.html.map(\.part) } == [["1.1"]])
        #expect(layout.attachments.map(\.info.part) == ["1.2", "2"])
        #expect(layout.attachments.map(\.info.mimeType) == ["image/png", "message/rfc822"])
    }

    @Test func keepsTextAfterAnAttachmentAndListsNamedTextFiles() {
        let layout = MessageLayout(
            multipart(
                "mixed",
                [
                    leaf("text/plain", "1"),
                    leaf("image/jpeg", "2", disposition: "attachment", name: "p.jpg"),
                    leaf("text/plain", "3"),
                    leaf("text/plain", "4", disposition: "attachment", name: "notes.txt"),
                    leaf("text/plain", "5", name: "log.txt"),
                ]))
        #expect(layout.body.map { $0.plain.map(\.part) } == [["1"], ["3"]])
        #expect(layout.attachments.map(\.info.part) == ["2", "4", "5"])
    }
}

struct DraftComposerTests {
    private let draft = MailDraft(
        from: "you@icloud.com", to: ["alex@example.com", "sam@example.com"], cc: ["cc@example.com"], bcc: [],
        subject: "Héllo", body: "Line one\nLine two", inReplyTo: "<a@example.com>",
        references: ["<r@example.com>", "<a@example.com>"])

    @Test func buildsAPlainTextDraft() throws {
        let data = try DraftComposer.message(
            draft, now: Date(timeIntervalSince1970: 1_796_119_200), messageID: "<fixed@icloud.com>")
        let text = String(decoding: data, as: UTF8.self)
        let expected = [
            "From: you@icloud.com", "Date: Tue, 01 Dec 2026 10:00:00 +0000", "Message-ID: <fixed@icloud.com>",
            "Subject: =?UTF-8?B?SMOpbGxv?=", "To: alex@example.com, sam@example.com", "Cc: cc@example.com",
            "In-Reply-To: <a@example.com>", "References: <r@example.com> <a@example.com>",
            "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: base64",
            "X-Uniform-Type-Identifier: com.apple.mail-draft", "", "TGluZSBvbmUNCkxpbmUgdHdv", "",
        ].joined(separator: "\r\n")
        #expect(text == expected)
    }

    @Test func makesItsOwnMessageIDOnTheSendersDomain() throws {
        let text = String(decoding: try DraftComposer.message(draft), as: UTF8.self)
        #expect(text.contains(/Message-ID: <[0-9a-f]{24}\.draft@icloud\.com>/))
    }

    @Test func refusesLineBreaksInHeaders() {
        var injected = draft
        injected.to = ["alex@example.com\r\nBcc: someone@example.com"]
        #expect(throws: ICloudError.self) { try DraftComposer.message(injected) }
        injected = draft
        injected.subject = "Hi\nX-Injected: 1"
        // A subject with a line break is encoded, so the break never reaches the header.
        let text = (try? DraftComposer.message(injected)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        #expect(!text.contains("X-Injected"))
    }

    @Test func wrapsLongBodiesAt76Columns() throws {
        var long = draft
        long.body = String(repeating: "x", count: 500)
        let text = String(decoding: try DraftComposer.message(long), as: UTF8.self)
        let body = text.components(separatedBy: "\r\n\r\n").last ?? ""
        #expect(body.components(separatedBy: "\r\n").allSatisfy { $0.count <= 76 })
    }
}

struct IMAPConversionTests {
    @Test func guessesWhatICloudFoldersAreFor() {
        #expect(IMAPConversions.specialUse(named: "INBOX", marked: false) == "\\Inbox")
        #expect(IMAPConversions.specialUse(named: "Deleted Messages", marked: false) == "\\Trash")
        #expect(IMAPConversions.specialUse(named: "Sent Messages", marked: false) == "\\Sent")
        #expect(IMAPConversions.specialUse(named: "Archive", marked: false) == "\\Archive")
        #expect(IMAPConversions.specialUse(named: "Work/Archive", marked: false) == nil)
        // A server that marks its folders is believed over a name.
        #expect(IMAPConversions.specialUse(named: "Trash", marked: true) == nil)
        #expect(IMAPConversions.specialUse(named: "inbox", marked: true) == "\\Inbox")
    }

    @Test func parsesMessageDates() {
        let expected = Date(timeIntervalSince1970: 1_796_119_200)
        #expect(MessageDate.parse("Tue, 01 Dec 2026 10:00:00 +0000") == expected)
        #expect(MessageDate.parse("1 Dec 2026 11:00:00 +0100 (CET)") == expected)
        #expect(MessageDate.parse("Tue, 1 Dec 2026 05:00 EST") == expected)
        #expect(MessageDate.parse("Tue, 01 Dec 26 10:00:00 GMT") == expected)
        #expect(MessageDate.parse("not a date") == nil)
        #expect(MessageDate.parse("31 Feb 2026 10:00:00 +0000") == nil)
        // A sender can put anything in the Date header. This took minutes before it was bounded.
        #expect(MessageDate.parse(String(repeating: "(", count: 200_000)) == nil)
    }

    @Test func textSearchesOnlyAskForACharsetWhenNeeded() {
        #expect(IMAPConversions.searchKey(IMAPSearchQuery()).needsCharset == false)
        #expect(IMAPConversions.searchKey(IMAPSearchQuery(subject: "report")).needsCharset == false)
        #expect(
            IMAPConversions.searchKey(IMAPSearchQuery(subject: "café", unseen: true)).needsCharset == true)
    }
}

struct MailReaderWriterTests {
    private static func message(
        _ uid: UInt32, _ subject: String, received: TimeInterval, flags: Set<String> = []
    )
        -> FakeIMAP.Stored
    {
        var message = IMAPMessage(uid: uid)
        message.envelope.subject = subject
        message.flags = flags
        message.internalDate = Date(timeIntervalSince1970: received)
        message.structure = IMAPBodyNode(
            type: "text/plain", parameters: ["charset": "utf-8"], encoding: "base64", size: 12)
        return FakeIMAP.Stored(message: message, parts: ["1": Data("SGVsbG8gdGhlcmU=".utf8)])
    }

    private static let mail = [
        message(1, "Oldest by UID, newest by date", received: 300),
        message(2, "Middle", received: 200, flags: ["\\Seen"]),
        message(3, "Newest by UID, oldest by date", received: 100, flags: ["\\Flagged"]),
    ]

    @Test func searchOrdersByReceivedDateAndOpensReadOnly() async throws {
        let fake = FakeIMAP(.mailbox(Self.mail))
        let reader = MailReader(client: fake, text: .marking)
        let page = try await reader.search(MailSearch(folder: "INBOX", limit: 2))
        #expect(page.total == 3)
        #expect(page.messages.map(\.uid) == [1, 2])
        #expect(page.nextOffset == 2)
        let unread = try await reader.search(MailSearch(folder: "INBOX", unreadOnly: true, limit: 10))
        #expect(unread.messages.map(\.uid) == [1, 3])
        #expect(fake.calls.contains("EXAMINE INBOX"))
        #expect(!fake.calls.contains { $0.hasPrefix("SELECT") || $0.hasPrefix("STORE") })
    }

    @Test func readsABodyThroughItsEncoding() async throws {
        let fake = FakeIMAP(.mailbox(Self.mail))
        let reader = MailReader(client: fake, text: .marking)
        let message = try await reader.message(in: "INBOX", uid: 2, maxBodyCharacters: 5)
        #expect(message.bodyFormat == .plain)
        #expect(message.body == "Hello")
        #expect(message.bodyTruncated)
        #expect(message.summary.seen)
        await #expect(throws: ICloudError.self) {
            try await reader.message(in: "INBOX", uid: 9, maxBodyCharacters: 5)
        }
    }

    @Test func aMissingFolderIsNotFound() async throws {
        let reader = MailReader(client: FakeIMAP(.mailbox()), text: .marking)
        do {
            _ = try await mappingFailures(.plain) {
                try await reader.search(MailSearch(folder: "Nope", limit: 5))
            }
            Issue.record("expected an error")
        } catch let error as ICloudError {
            #expect(
                error == .notFound("That folder does not exist. List the folders to see valid paths."))
        }
    }

    @Test func findsTrashArchiveAndDraftsByName() async throws {
        let reader = MailReader(client: FakeIMAP(.mailbox()), text: .marking)
        #expect(try await reader.path(of: .trash) == "Deleted Messages")
        #expect(try await reader.path(of: .archive) == "Archive")
        #expect(try await reader.path(of: .drafts) == "Drafts")
    }

    private func writer(_ state: FakeIMAP.State) -> (FakeIMAP, MailWriter<FakeIMAP>) {
        let fake = FakeIMAP(state)
        return (fake, MailWriter(reader: MailReader(client: fake, text: .marking)))
    }

    @Test func movesWithCopyThenRemoveWhenThereIsNoMove() async throws {
        let (fake, writer) = writer(.mailbox(Self.mail))
        let ref = try await writer.reader.messageRef(in: "INBOX", uid: 2)
        let result = try await writer.move(ref, to: "Archive")
        #expect(result.folder == "Archive")
        #expect(result.uid != nil)
        let writes = fake.calls.filter {
            !$0.hasPrefix("STATUS") && !$0.hasPrefix("EXAMINE") && !$0.hasPrefix("FETCH")
        }
        #expect(writes == ["SELECT INBOX", "COPY 2 Archive", "REMOVE 2"])
    }

    @Test func usesMoveWhenTheServerHasIt() async throws {
        var state = FakeIMAP.State.mailbox(Self.mail)
        state.capabilities.insert("MOVE")
        let (fake, writer) = writer(state)
        _ = try await writer.move(try await writer.reader.messageRef(in: "INBOX", uid: 2), to: "Archive")
        #expect(fake.calls.contains("MOVE 2 Archive"))
        #expect(!fake.calls.contains { $0.hasPrefix("COPY") || $0.hasPrefix("REMOVE") })
    }

    @Test func refusesToMoveWithoutMoveOrUIDPLUS() async throws {
        var state = FakeIMAP.State.mailbox(Self.mail)
        state.capabilities = ["IMAP4REV1"]
        let (fake, writer) = writer(state)
        let ref = try await writer.reader.messageRef(in: "INBOX", uid: 2)
        await #expect(throws: ICloudError.self) { try await writer.move(ref, to: "Archive") }
        #expect(
            !fake.calls.contains { $0.hasPrefix("COPY") || $0.hasPrefix("REMOVE") || $0.hasPrefix("MOVE") })
    }

    @Test func leavesTheOriginalWhenTheCopyIsNotConfirmed() async throws {
        var state = FakeIMAP.State.mailbox(Self.mail)
        state.confirmsCopies = false
        let (fake, writer) = writer(state)
        let ref = try await writer.reader.messageRef(in: "INBOX", uid: 2)
        await #expect(throws: ICloudError.self) { try await writer.move(ref, to: "Archive") }
        #expect(!fake.calls.contains { $0.hasPrefix("REMOVE") })
        #expect(fake.state.withLock { $0.mail["INBOX"]?.count } == 3)
    }

    @Test func refusesAMoveToTheSameFolderOrARebuiltOne() async throws {
        let (fake, writer) = writer(.mailbox(Self.mail))
        var ref = try await writer.reader.messageRef(in: "INBOX", uid: 2)
        await #expect(throws: ICloudError.self) { try await writer.move(ref, to: "INBOX") }
        ref.uidValidity = 99
        let stale = ref
        do {
            _ = try await writer.move(stale, to: "Archive")
            Issue.record("expected an error")
        } catch let error as ICloudError {
            guard case .changedSincePreview = error else {
                Issue.record("expected changedSincePreview, got \(error)")
                return
            }
        }
        #expect(!fake.calls.contains { $0.hasPrefix("COPY") })
    }

    @Test func setsOnlyTheNamedFlagOnTheNamedMessage() async throws {
        let (fake, writer) = writer(.mailbox(Self.mail))
        try await writer.setFlag(
            .seen, on: true, for: try await writer.reader.messageRef(in: "INBOX", uid: 1))
        #expect(fake.calls.filter { $0.hasPrefix("STORE") } == ["STORE +\\Seen 1"])
    }

    @Test func aWriteWithNoAnswerIsUnconfirmed() async throws {
        var state = FakeIMAP.State.mailbox(Self.mail)
        state.failures["STORE"] = .noAnswer(code: "TIMEOUT")
        state.failures["APPEND"] = .noAnswer(code: "TIMEOUT")
        let (_, writer) = writer(state)
        let ref = try await writer.reader.messageRef(in: "INBOX", uid: 1)
        for work in [
            { try await writer.setFlag(.seen, on: true, for: ref) },
            {
                _ = try await writer.saveDraft(
                    MailDraft(
                        from: "you@icloud.com", to: [], cc: [], bcc: [], subject: "s", body: "b",
                        inReplyTo: nil,
                        references: []), in: "Drafts")
            },
        ] as [@Sendable () async throws -> Void] {
            do {
                try await work()
                Issue.record("expected an error")
            } catch let error as ICloudError {
                guard case .unconfirmedWrite = error else {
                    Issue.record("expected unconfirmedWrite, got \(error)")
                    continue
                }
            }
        }
    }
}

struct AllFoldersSearcherTests {
    private static func state(folders: Int) -> FakeIMAP.State {
        var state = FakeIMAP.State()
        for index in 1...folders {
            let path = "F\(index)"
            state.folders.append(IMAPFolder(path: path, delimiter: "/"))
            var message = IMAPMessage(uid: 1)
            message.envelope.subject = "Report \(index)"
            message.internalDate = Date(timeIntervalSince1970: TimeInterval(index))
            state.mail[path] = [FakeIMAP.Stored(message: message)]
        }
        state.folders.append(IMAPFolder(path: "Empty", delimiter: "/"))
        return state
    }

    @Test func mergesNewestFirstAndLogsOutEveryExtraConnection() async throws {
        let state = Self.state(folders: 40)
        let primary = FakeIMAP(state)
        let extras = Mutex<[FakeIMAP]>([])
        var searcher = AllFoldersSearcher(primary: MailReader(client: primary, text: .marking))
        searcher.openExtra = {
            let extra = FakeIMAP(state)
            extras.withLock { $0.append(extra) }
            return MailReader(client: extra, text: .marking)
        }
        let result = try await searcher.search(AllFoldersSearch(subject: "Report", limit: 5))
        #expect(result.total == 40)
        #expect(result.complete)
        #expect(result.messages.map(\.folder) == ["F40", "F39", "F38", "F37", "F36"])
        #expect(result.foldersSkippedEmpty == 1)

        // Never more than the limit in all, and none left open. Logouts happen just after the result.
        let opened = extras.withLock { $0 }
        #expect(opened.count <= AllFoldersSearch.maxConnections - 1)
        #expect(!opened.isEmpty)
        for _ in 0..<200 where !opened.allSatisfy({ $0.calls.contains("LOGOUT") }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(opened.allSatisfy { $0.calls.contains("LOGOUT") })
        // The caller's own connection is the caller's to close.
        #expect(!primary.calls.contains("LOGOUT"))
        // Searching only ever opens folders read-only.
        #expect(!(opened + [primary]).contains { $0.calls.contains { $0.hasPrefix("SELECT") } })
    }

    @Test func carriesOnWhenExtraConnectionsCannotBeOpened() async throws {
        var searcher = AllFoldersSearcher(
            primary: MailReader(client: FakeIMAP(Self.state(folders: 20)), text: .marking))
        searcher.openExtra = { throw IMAPFailure.noAnswer(code: "CONNECT_FAILED") }
        let result = try await searcher.search(AllFoldersSearch(subject: "Report", limit: 50))
        #expect(result.total == 20)
        #expect(result.complete)
    }
}
