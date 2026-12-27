import Foundation
import ICloudCore
import Synchronization
import Testing

@testable import ICloudMail

// The cases of the TypeScript server's test/mail/operations.test.ts, on the Swift reader.

private let megabyte = 1024 * 1024

/// A message as the TypeScript tests' `message(uid)` makes it.
private func message(
    _ uid: UInt32, flags: Set<String> = [], received: Date? = nil,
    structure: IMAPBodyNode = IMAPBodyNode(type: "text/plain", parameters: ["charset": "utf-8"]),
    parts: [String: String] = [:], headers: String = ""
) -> FakeIMAP.Stored {
    var message = IMAPMessage(uid: uid)
    message.flags = flags
    message.size = 1000
    message.internalDate = received ?? day(11, Int(uid))
    message.envelope.subject = "Message \(uid)"
    message.envelope.from = [MailAddress(name: "Alice", address: "alice@example.com")]
    message.envelope.to = [MailAddress(name: nil, address: "me@icloud.com")]
    message.envelope.messageID = "<\(uid)@example.com>"
    message.structure = structure
    message.headers = headers
    return FakeIMAP.Stored(message: message, parts: parts.mapValues { Data($0.utf8) })
}

private func day(_ month: Int, _ day: Int) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return calendar.date(from: DateComponents(year: 2026, month: month, day: day)) ?? .distantPast
}

private func part(
    _ number: String, _ type: String, size: Int? = nil, disposition: String? = nil, filename: String? = nil
) -> IMAPBodyNode {
    IMAPBodyNode(
        type: type, part: number, disposition: disposition,
        dispositionParameters: filename.map { ["filename": $0] } ?? [:], size: size)
}

private func multipart(_ type: String, part: String? = nil, _ children: [IMAPBodyNode]) -> IMAPBodyNode {
    IMAPBodyNode(type: "multipart/\(type)", part: part, children: children)
}

private func reader(_ mail: [FakeIMAP.Stored], in folder: String = "INBOX") -> (
    FakeIMAP, MailReader<FakeIMAP>
) {
    var state = FakeIMAP.State.mailbox()
    state.mail[folder] = mail
    let fake = FakeIMAP(state)
    return (fake, MailReader(client: fake, text: .live))
}

extension FakeIMAP {
    fileprivate var downloads: [String] { calls.filter { $0.hasPrefix("FETCHPART") } }
    fileprivate var opens: [String] { calls.filter { $0.hasPrefix("EXAMINE") || $0.hasPrefix("SELECT") } }
}

@Suite struct ListFoldersTests {
    @Test func mapsFoldersWithCountsSpecialUseAndSelectabilitySortedByPath() async throws {
        var state = FakeIMAP.State()
        state.folders = [
            IMAPFolder(path: "Sent Messages", delimiter: "/", specialUse: "\\Sent"),
            IMAPFolder(path: "INBOX", delimiter: "/", specialUse: "\\Inbox"),
            IMAPFolder(path: "Archive", delimiter: "/", selectable: false),
        ]
        state.mail["INBOX"] = [message(1), message(2, flags: ["\\Seen"]), message(3)]
        let folders = try await MailReader(client: FakeIMAP(state), text: .live).folders()
        #expect(folders.map(\.path) == ["Archive", "INBOX", "Sent Messages"])
        #expect(
            folders[1]
                == MailFolder(
                    path: "INBOX", name: "INBOX", delimiter: "/", specialUse: "\\Inbox", subscribed: true,
                    selectable: true, messages: 3, unseen: 2))
        #expect(!folders[0].selectable)
        #expect(folders[0].messages == nil)
        #expect(folders[0].unseen == nil)
    }

    @Test func namesANestedFolderByItsLastPart() async throws {
        var state = FakeIMAP.State()
        state.folders = [IMAPFolder(path: "Work/Clients/Acme", delimiter: "/")]
        let folders = try await MailReader(client: FakeIMAP(state), text: .live).folders()
        #expect(folders.first?.name == "Acme")
    }
}

@Suite struct SearchQueryTests {
    @Test func listsEverythingWhenThereAreNoFilters() {
        #expect(IMAPSearchQuery(MailSearch(folder: "INBOX", limit: 25)) == IMAPSearchQuery())
    }

    @Test func mapsEveryFilter() {
        let search = MailSearch(
            folder: "INBOX", since: day(11, 1), before: day(12, 1), from: "alice", to: "me",
            subject: "invoice",
            text: "paid", unreadOnly: true, flaggedOnly: true, limit: 25)
        #expect(
            IMAPSearchQuery(search)
                == IMAPSearchQuery(
                    since: day(11, 1), before: day(12, 1), from: "alice", to: "me", subject: "invoice",
                    text: "paid", unseen: true, flagged: true))
    }

    @Test func ignoresFalseBooleanFilters() {
        let search = MailSearch(folder: "INBOX", unreadOnly: false, flaggedOnly: false, limit: 25)
        #expect(IMAPSearchQuery(search) == IMAPSearchQuery())
    }
}

@Suite struct SearchMessagesTests {
    private static var inbox: [FakeIMAP.Stored] {
        (1...5).map { message($0, flags: $0 == 4 ? ["\\Seen", "\\Flagged"] : []) }
    }

    @Test func returnsTheNewestPageFirstOpenedReadOnly() async throws {
        let (fake, reader) = reader(Self.inbox)
        let page = try await reader.search(MailSearch(folder: "INBOX", limit: 2))
        #expect(fake.opens == ["EXAMINE INBOX"])
        #expect(fake.state.withLock { $0.searches } == [IMAPSearchQuery()])
        #expect(page.folder == "INBOX")
        #expect(page.total == 5)
        #expect(page.offset == 0)
        #expect(page.limit == 2)
        #expect(page.nextOffset == 2)
        #expect(page.messages.map(\.uid) == [5, 4])
        #expect(page.messages[1].seen)
        #expect(page.messages[1].flagged)
        #expect(!page.messages[1].answered)
        #expect(
            page.messages[0]
                == MessageSummary(
                    uid: 5, subject: "Message 5",
                    from: [MailAddress(name: "Alice", address: "alice@example.com")],
                    to: [MailAddress(name: nil, address: "me@icloud.com")], date: day(11, 5), seen: false,
                    flagged: false, answered: false, hasAttachments: false, size: 1000,
                    messageID: "<5@example.com>"))
    }

    @Test func ordersByReceivedDateNotUIDSoFiledMailComesNewestFirst() async throws {
        // UIDs follow the order mail was moved into a folder, not when it arrived.
        let (_, reader) = reader([
            message(1, received: day(7, 21)), message(2, received: day(7, 30)),
            message(3, received: day(7, 24)), message(4, received: day(7, 24)),
        ])
        let first = try await reader.search(MailSearch(folder: "INBOX", limit: 3))
        #expect(first.messages.map(\.uid) == [2, 4, 3])
        #expect(first.nextOffset == 3)
        let rest = try await reader.search(MailSearch(folder: "INBOX", limit: 3, offset: 3))
        #expect(rest.messages.map(\.uid) == [1])
    }

    @Test func fallsBackToUIDOrderPastTheDateSortingLimit() async throws {
        let limit = MailReader<FakeIMAP>.maxDateSorted
        let (fake, reader) = reader([message(1), message(2)])
        fake.state.withLock { $0.searchResult = Array(1...UInt32(limit + 1)) }
        let page = try await reader.search(MailSearch(folder: "INBOX", limit: 2, offset: limit - 1))
        #expect(page.total == limit + 1)
        #expect(page.messages.map(\.uid) == [2, 1])
        // One fetch, for the page: no dates were read.
        #expect(fake.calls.filter { $0.hasPrefix("FETCH ") } == ["FETCH 2"])
    }

    @Test func pagesToTheEnd() async throws {
        let (_, reader) = reader(Self.inbox)
        let page = try await reader.search(MailSearch(folder: "INBOX", limit: 2, offset: 4))
        #expect(page.messages.map(\.uid) == [1])
        #expect(page.nextOffset == nil)
    }

    @Test func doesNotFetchWhenNothingMatches() async throws {
        let (fake, reader) = reader([])
        let page = try await reader.search(MailSearch(folder: "INBOX", subject: "nope", limit: 25))
        #expect(page.total == 0)
        #expect(page.nextOffset == nil)
        #expect(page.messages.isEmpty)
        #expect(!fake.calls.contains { $0.hasPrefix("FETCH") })
    }

    @Test func failsInsteadOfReportingNoMessagesWhenICloudRefusesTheSearch() async throws {
        let (fake, reader) = reader(Self.inbox)
        fake.state.withLock { $0.failures["SEARCH"] = .refused(code: "NO") }
        await #expect(throws: ICloudError.unavailable(.init(code: "SEARCH_REFUSED"))) {
            try await reader.search(MailSearch(folder: "INBOX", limit: 25))
        }
    }
}

@Suite struct ReadMessageTests {
    @Test func returnsHeadersThePlainTextBodyAndAttachments() async throws {
        var invoice = message(
            7, flags: ["\\Answered"],
            structure: multipart(
                "mixed",
                [
                    multipart(
                        "alternative", part: "1", [part("1.1", "text/plain"), part("1.2", "text/html")]),
                    part(
                        "2", "application/pdf", size: 2048, disposition: "attachment", filename: "invoice.pdf"
                    ),
                ]),
            parts: ["1.1": "Hi,\r\n\r\n\r\n\r\nYour invoice is attached.\r\n", "1.2": "<p>x</p>"])
        invoice.message.envelope = IMAPEnvelope(
            subject: "Invoice", date: Date(timeIntervalSince1970: 1_795_167_000),
            from: [MailAddress(name: "Shop", address: "billing@shop.example")],
            to: [MailAddress(name: nil, address: "me@icloud.com")],
            cc: [MailAddress(name: "Bob", address: "bob@example.com")],
            replyTo: [MailAddress(name: nil, address: "support@shop.example")], messageID: "<7@shop.example>",
            inReplyTo: "<prev@shop.example>")
        let (fake, reader) = reader([invoice])

        let result = try await reader.message(in: "INBOX", uid: 7, maxBodyCharacters: 20_000)

        #expect(fake.opens == ["EXAMINE INBOX"])
        #expect(fake.downloads.count == 1)
        #expect(fake.downloads.first?.hasPrefix("FETCHPART 7 1.1 ") == true)
        #expect(result.folder == "INBOX")
        #expect(result.summary.uid == 7)
        #expect(result.summary.subject == "Invoice")
        #expect(result.summary.date == Date(timeIntervalSince1970: 1_795_167_000))
        #expect(result.summary.answered)
        #expect(result.summary.hasAttachments)
        #expect(result.cc == [MailAddress(name: "Bob", address: "bob@example.com")])
        #expect(result.bcc.isEmpty)
        #expect(result.replyTo == [MailAddress(name: nil, address: "support@shop.example")])
        #expect(result.inReplyTo == "<prev@shop.example>")
        #expect(result.bodyFormat == .plain)
        #expect(result.body == "Hi,\n\nYour invoice is attached.")
        #expect(!result.bodyTruncated)
        #expect(result.attachments.map(\.part) == ["2"])
        #expect(result.attachments.first?.filename == "invoice.pdf")
        #expect(result.attachments.first?.size == 2048)
    }

    @Test func convertsHTMLOnlyMailToText() async throws {
        let (_, reader) = reader([
            message(
                3, structure: IMAPBodyNode(type: "text/html"),
                parts: ["1": "<div><b>Hello</b> <i>there</i></div><script>evil()</script>"])
        ])
        let result = try await reader.message(in: "INBOX", uid: 3, maxBodyCharacters: 20_000)
        #expect(result.bodyFormat == .html)
        #expect(result.body == "Hello there")
    }

    @Test func fallsBackToHTMLWhenThePlainPartIsEmpty() async throws {
        let (_, reader) = reader([
            message(
                3, structure: multipart("alternative", [part("1", "text/plain"), part("2", "text/html")]),
                parts: ["1": "  \r\n", "2": "<p>Real body</p>"])
        ])
        let result = try await reader.message(in: "INBOX", uid: 3, maxBodyCharacters: 20_000)
        #expect(result.bodyFormat == .html)
        #expect(result.body == "Real body")
    }

    @Test func truncatesLongBodies() async throws {
        let (_, reader) = reader([message(1, parts: ["1": String(repeating: "x", count: 500)])])
        let result = try await reader.message(in: "INBOX", uid: 1, maxBodyCharacters: 100)
        #expect(result.body.count == 100)
        #expect(result.bodyTruncated)
    }

    @Test func readsTextOnBothSidesOfAnAttachmentInOrder() async throws {
        let (_, reader) = reader([
            message(
                1,
                structure: multipart(
                    "mixed",
                    [
                        part("1", "text/plain"), part("2", "image/jpeg", disposition: "inline"),
                        part("3", "text/html"), part("4", "text/plain"),
                    ]),
                parts: ["1": "Before", "3": "<p>After</p>", "4": "List footer"])
        ])
        let result = try await reader.message(in: "INBOX", uid: 1, maxBodyCharacters: 20_000)
        #expect(result.body == "Before\n\nAfter\n\nList footer")
        #expect(result.bodyFormat == .html)
        #expect(!result.bodyTruncated)
        #expect(result.attachments.map(\.part) == ["2"])
    }

    @Test func stopsDownloadingOnceItHasMoreTextThanWasAskedFor() async throws {
        let (fake, reader) = reader([
            message(
                1, structure: multipart("mixed", [part("1", "text/plain"), part("2", "text/plain")]),
                parts: ["1": String(repeating: "x", count: 200), "2": "more"])
        ])
        let result = try await reader.message(in: "INBOX", uid: 1, maxBodyCharacters: 100)
        #expect(result.body == String(repeating: "x", count: 100))
        #expect(result.bodyTruncated)
        #expect(fake.downloads.count == 1)
    }

    private func read(_ type: String, _ content: String, charset: String? = nil, size: Int? = nil)
        async throws
        -> MailMessage
    {
        let structure = IMAPBodyNode(
            type: type, parameters: charset.map { ["charset": $0] } ?? [:], size: size)
        let (_, reader) = reader([message(1, structure: structure, parts: ["1": content])])
        return try await reader.message(in: "INBOX", uid: 1, maxBodyCharacters: 20_000)
    }

    @Test func findsTheTextBehindAHugeStyleBlockAndEmbeddedImages() async throws {
        let html =
            "<style>\(String(repeating: "a{color:red}", count: megabyte / 4))</style><p>Hello</p>"
            + "<img src=\"data:image/png;base64,\(String(repeating: "A", count: 3 * megabyte))\"><p>there</p>"
        let result = try await read("text/html", html)
        #expect(result.body == "Hello\n\nthere")
        #expect(!result.bodyTruncated)
    }

    @Test func saysSoWhenTheTextIsOutOfReach() async throws {
        let html = "<style>\(String(repeating: "a", count: 11 * megabyte))</style><p>Hello</p>"
        let result = try await read("text/html", html)
        #expect(result.body.isEmpty)
        #expect(result.bodyTruncated)
    }

    @Test func saysSoWhenPlainTextIsCutEvenIfLittleOfItIsLeftToShow() async throws {
        let over = try await read("text/plain", "Hi\(String(repeating: " ", count: 2 * megabyte))the rest")
        #expect(over.body == "Hi")
        #expect(over.bodyTruncated)
        let fits = try await read("text/plain", "Hi\(String(repeating: " ", count: 2 * megabyte - 2))")
        #expect(fits.body == "Hi")
        #expect(!fits.bodyTruncated)
    }

    @Test func goesByTheSizeOnTheServerWhenAnEncodedPartIsCutBeforeDecoding() async throws {
        // 3 MB as stored, 1 MB once decoded: what was downloaded decodes to less than the limit,
        // but the size on the server says there was more.
        let stored = "Hi" + String(repeating: "=20", count: megabyte)
        let structure = IMAPBodyNode(
            type: "text/plain", parameters: ["charset": "ISO-2022-JP"], encoding: "quoted-printable",
            size: stored.utf8.count)
        let (_, reader) = reader([message(1, structure: structure, parts: ["1": stored])])
        let result = try await reader.message(in: "INBOX", uid: 1, maxBodyCharacters: 20_000)
        #expect(result.body == "Hi")
        #expect(result.bodyTruncated)
    }

    @Test func reportsNoBodyForAttachmentOnlyMail() async throws {
        let (fake, reader) = reader([
            message(1, structure: IMAPBodyNode(type: "image/jpeg", disposition: "attachment", size: 10))
        ])
        let result = try await reader.message(in: "INBOX", uid: 1, maxBodyCharacters: 100)
        #expect(result.bodyFormat == .none)
        #expect(result.body.isEmpty)
        #expect(result.summary.hasAttachments)
        #expect(fake.downloads.isEmpty)
    }

    @Test func anUnknownUIDIsNotFound() async throws {
        let (_, reader) = reader([])
        await #expect(throws: ICloudError.notFound("No message with UID 99 in \"INBOX\"")) {
            try await reader.message(in: "INBOX", uid: 99, maxBodyCharacters: 100)
        }
    }
}

@Suite struct ListAttachmentsTests {
    @Test func returnsAttachmentMetadataWithoutDownloadingAnything() async throws {
        let (fake, reader) = reader(
            [
                message(
                    2,
                    structure: multipart(
                        "mixed",
                        [
                            part("1", "text/plain"),
                            part(
                                "2", "image/jpeg", size: 99, disposition: "attachment", filename: "photo.jpg"),
                        ]))
            ], in: "Archive")
        let attachments = try await reader.attachments(in: "Archive", uid: 2)
        #expect(
            attachments == [
                MailAttachmentInfo(
                    part: "2", filename: "photo.jpg", mimeType: "image/jpeg", size: 99,
                    disposition: .attachment,
                    contentID: nil)
            ])
        #expect(fake.downloads.isEmpty)
        #expect(fake.opens == ["EXAMINE Archive"])
    }

    @Test func anUnknownUIDIsNotFound() async throws {
        let (_, reader) = reader([])
        await #expect(throws: ICloudError.notFound("No message with UID 1 in \"INBOX\"")) {
            try await reader.attachments(in: "INBOX", uid: 1)
        }
    }
}

@Suite struct DownloadAttachmentTests {
    private static let limit = 10 * megabyte

    /// An attachment of `bytes`, sized as base64 in 76-character lines with CRLF.
    private func attached(_ bytes: Int) -> (FakeIMAP, MailReader<FakeIMAP>) {
        let size = Int((Double(bytes) / 57).rounded(.up)) * 78
        var stored = message(
            1, structure: IMAPBodyNode(type: "application/pdf", disposition: "attachment", size: size))
        stored.parts["1"] = Data(count: bytes)
        return reader([stored])
    }

    @Test func acceptsAnAttachmentOfExactlyTheLimitDespiteBase64LineBreaks() async throws {
        let (_, reader) = attached(Self.limit)
        let result = try await reader.downloadAttachment(in: "INBOX", uid: 1, part: "1", maxBytes: Self.limit)
        #expect(result.data.count == Self.limit)
    }

    @Test func refusesOneJustOverTheLimitAndAMuchBiggerOneWithoutDownloadingIt() async throws {
        let (_, over) = attached(Self.limit + 1)
        do {
            _ = try await over.downloadAttachment(in: "INBOX", uid: 1, part: "1", maxBytes: Self.limit)
            Issue.record("expected a refusal")
        } catch ICloudError.limitExceeded(let message) {
            #expect(message.contains("over the 10.0 MB limit"))
        }
        let (fake, big) = attached(11 * megabyte)
        do {
            _ = try await big.downloadAttachment(in: "INBOX", uid: 1, part: "1", maxBytes: Self.limit)
            Issue.record("expected a refusal")
        } catch ICloudError.limitExceeded(let message) {
            #expect(message.contains("over the 10.0 MB"))
        }
        #expect(fake.downloads.isEmpty)
    }

    @Test func onlyReadsPartsThatAreAttachments() async throws {
        let (fake, reader) = reader([
            message(
                1,
                structure: multipart(
                    "mixed", [part("1", "text/plain"), part("2", "image/png", disposition: "attachment")]),
                parts: ["1": "the body", "2": "png"])
        ])
        await #expect(throws: ICloudError.self) {
            try await reader.downloadAttachment(in: "INBOX", uid: 1, part: "1", maxBytes: Self.limit)
        }
        #expect(fake.downloads.isEmpty)
    }
}

@Suite struct MailboxStateTests {
    @Test func readsUIDCountersWithStatusWithoutSelectingTheFolder() async throws {
        let (fake, reader) = reader([message(3), message(7)])
        fake.state.withLock { $0.uidValidity["INBOX"] = 4_000_000_000 }
        #expect(
            try await reader.mailboxState(of: "INBOX")
                == MailboxState(path: "INBOX", uidValidity: 4_000_000_000, uidNext: 8, messages: 2))
        #expect(fake.opens.isEmpty)
    }

    private static let missing = ICloudError.notFound(
        "Folder \"Nope\" does not exist or has no UIDs. Use mail_list_folders to see valid paths.")

    @Test func aMissingFolderIsNotFound() async throws {
        let (_, reader) = reader([])
        await #expect(throws: Self.missing) { try await reader.mailboxState(of: "Nope") }
    }

    @Test func doesNotCallAFolderMissingWhenStatusJustFailed() async throws {
        let (fake, reader) = reader([])
        fake.state.withLock { $0.refusedStatus = ["INBOX"] }
        await #expect(throws: ICloudError.unavailable(.init(code: "STATUS_FAILED"))) {
            try await reader.mailboxState(of: "INBOX")
        }
    }

    @Test func stillExplainsAFolderThatOnlyHoldsOtherFolders() async throws {
        var state = FakeIMAP.State()
        state.folders = [IMAPFolder(path: "Projects", delimiter: "/", selectable: false)]
        let reader = MailReader(client: FakeIMAP(state), text: .live)
        await #expect(throws: ICloudError.self) { try await reader.mailboxState(of: "Projects") }
        do {
            _ = try await reader.mailboxState(of: "Projects")
        } catch ICloudError.notFound(let message) {
            #expect(message.hasPrefix("Folder \"Projects\" does not exist or has no UIDs."))
        }
    }
}

@Suite struct NewMessagesTests {
    private func list(_ uid: UInt32) -> FakeIMAP.Stored {
        message(uid, headers: "List-ID: <news.example.com>\r\n\r\n")
    }

    @Test func listsOnlyUIDsInTheRangeNewestFirstReadOnlyWithAMailingListFlag() async throws {
        let (fake, reader) = reader([message(4), list(5), message(6), message(9)])
        let result = try await reader.newMessages(in: "INBOX", uids: 5..<9, limit: 10)
        #expect(result.total == 2)
        #expect(result.messages.map(\.uid) == [6, 5])
        #expect(result.messages.map(\.mailingList) == [false, true])
        #expect(fake.state.withLock { $0.searches } == [IMAPSearchQuery(uids: 5...8)])
        #expect(fake.opens == ["EXAMINE INBOX"])
        #expect(fake.downloads.isEmpty)
    }

    @Test func capsAtLimitButCountsEverything() async throws {
        let (_, reader) = reader([message(1), message(2), message(3)])
        let result = try await reader.newMessages(in: "INBOX", uids: 1..<4, limit: 2)
        #expect(result.total == 3)
        #expect(result.messages.map(\.uid) == [3, 2])
    }

    @Test func dropsTheHighestUIDWhenIMAPReturnsItFromOutsideTheRange() async throws {
        // `n:m` past the end matches the last message, whatever its UID.
        let (fake, reader) = reader([message(3)])
        fake.state.withLock { $0.searchResult = [3] }
        let result = try await reader.newMessages(in: "INBOX", uids: 5..<9, limit: 10)
        #expect(result == NewMailPage(total: 0, messages: []))
    }

    @Test func failsWhenICloudRefusesTheSearch() async throws {
        let (fake, reader) = reader([message(1)])
        fake.state.withLock { $0.failures["SEARCH"] = .refused(code: "NO") }
        await #expect(throws: ICloudError.unavailable(.init(code: "SEARCH_REFUSED"))) {
            try await reader.newMessages(in: "INBOX", uids: 1..<2, limit: 10)
        }
    }

    @Test func doesNothingForAnEmptyRange() async throws {
        let (fake, reader) = reader([message(1)])
        #expect(
            try await reader.newMessages(in: "INBOX", uids: 5..<5, limit: 10)
                == NewMailPage(total: 0, messages: []))
        #expect(fake.calls.isEmpty)
    }
}
