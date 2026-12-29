import DAVKit
import DAVTestSupport
import ICloudContacts
import JSONKit
import MCPToolKit
import Testing
import ToolTestSupport

@testable import ContactsTools

/// The tools over the real contacts module, with a fake iCloud at the HTTP seam.
private struct Setup {
    let book: FakeAddressBook
    let tester: ToolTester

    init(routes: [FakeICloud.Route] = []) throws {
        book = FakeAddressBook(routes: routes)
        tester = ToolTester(
            ContactsTools(contacts: ICloudContactsProvider(transport: book.iCloud, advice: .tools)))
    }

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

@Suite struct ContactsToolListingTests {
    @Test(arguments: [
        "contacts_search_contacts", "contacts_get_contact", "contacts_create_contact",
        "contacts_update_contact",
    ])
    func isListedAsTheTypeScriptServerListsIt(name: String) throws {
        let tool = try #require(try Setup().tester.registry.tools.first { $0.name == name })
        #expect(.object(tool.listing) == (try GoldenTools.listing(of: name)))
    }

    @Test func hasNoOtherTools() throws {
        #expect(try Setup().tester.registry.tools.count == 4)
    }
}

@Suite struct ContactsReadToolTests {
    @Test func searchesWithReadsOnly() async throws {
        let setup = try Setup()
        let output = try await setup.call("contacts_search_contacts", ["query": " acme ", "limit": 1])
        #expect(output.structured?["count"] == 1)
        #expect(output.structured?["truncated"] == true)
        #expect(output.structured?["contacts"]?[0]?["name"] == "Acme Ltd")
        #expect(Set(setup.book.requests.map(\.method)) == ["PROPFIND", "REPORT"])
    }

    @Test func getsAContactWithoutItsPhoto() async throws {
        let output = try await Setup().call("contacts_get_contact", ["contactId": "card/jane.vcf"])
        let contact = output.structured?["contact"]
        #expect(contact?["birthday"] == "1980-02-29")
        #expect(contact?["hasPhoto"] == true)
        #expect(contact?["structuredName"]?["suffix"] == .null)
        #expect(!output.text.contains("/9j/4AAQ"))
    }

    @Test(arguments: ["card/nobody.vcf", "card/group.vcf"])
    func saysWhenThereIsNoSuchContact(id: JSON) async throws {
        let output = try await Setup().call("contacts_get_contact", ["contactId": id])
        #expect(output.isError)
        #expect(output.text.hasPrefix("No contact with id \(id.stringValue ?? "")"))
    }

    @Test(
        arguments: [
            [:], ["query": "   "], ["query": .string(String(repeating: "x", count: 201))],
            ["query": "a", "limit": 0], ["query": "a", "limit": 101],
        ] as [JSONObject])
    func checksSearchArguments(arguments: JSONObject) async throws {
        let setup = try Setup()
        #expect(try await setup.call("contacts_search_contacts", arguments).isError)
        #expect(setup.book.requests.isEmpty)
    }

    @Test func reportsRejectedCredentialsWithoutLeakingThem() async throws {
        let setup = try Setup(routes: [{ _ in DAVResponse(status: 401) }])
        let output = try await setup.call("contacts_search_contacts", ["query": "jane"])
        #expect(output.isError)
        #expect(output.text.contains("rejected the Apple ID or app-specific password"))
        #expect(!output.text.contains(ToolTester.appleID))
        #expect(setup.tester.authFailures == 1)
        #expect(!setup.tester.logHoldsCredentials)
    }

    @Test func namesTheStatusWhenICloudFails() async throws {
        let setup = try Setup(routes: [{ _ in DAVResponse(status: 503) }])
        let output = try await setup.call("contacts_get_contact", ["contactId": "card/jane.vcf"])
        #expect(output.text == "iCloud Contacts returned HTTP 503")
        #expect(setup.tester.authFailures == 0)
    }
}

@Suite struct ContactsWriteToolTests {
    private static let sam: JSONObject = [
        "given": "Sam", "family": "Smith", "organization": "Widgets, Inc",
        "emails": [
            ["label": "work", "value": "sam@widgets.example", "primary": true],
            ["label": "Gym", "value": "sam@gym.example"],
        ],
        "phones": [["label": "mobile", "value": "+44 7700 900999"]],
        "addresses": [["label": "home", "street": "2 Low Rd\nFlat 3", "city": "Leeds"]],
        "urls": [["label": "homepage", "value": "https://sam.example/"]],
        "birthday": "--07-04", "note": "Line one\nLine two",
    ]

    @Test func previewsANewContactThenSavesItOnce() async throws {
        let setup = try Setup()
        let preview = try await setup.call("contacts_create_contact", Self.sam)
        #expect(preview.structured?["status"] == "preview")
        #expect(preview.preview?["action"] == "create contact")
        #expect(preview.preview?["addressBookId"] == "card")
        #expect(preview.preview?["possibleDuplicates"] == [])
        let contact = preview.preview?["contact"]
        #expect(
            contact?.objectValue?.keys == [
                "name", "structuredName", "nickname", "organization", "department", "subDepartments",
                "jobTitle", "emails", "phones", "addresses", "urls", "birthday", "note",
            ])
        #expect(contact?["name"] == "Sam Smith")
        #expect(contact?["emails"]?[1] == ["label": "gym", "value": "sam@gym.example", "primary": false])
        #expect(contact?["addresses"]?[0]?["street"] == "2 Low Rd\nFlat 3")
        #expect(contact?["birthday"] == "--07-04")
        #expect(setup.book.puts.isEmpty)

        var confirmed = Self.sam
        confirmed["confirmToken"] = preview.structured?["confirmToken"]
        let done = try await setup.call("contacts_create_contact", confirmed)
        #expect(done.structured?["status"] == "done")
        let id = try #require(done.structured?["contactId"]?.stringValue)
        #expect(id.wholeMatch(of: /card\/[0-9A-F-]{36}\.vcf/) != nil)
        #expect(setup.book.puts.map { $0.headers["If-None-Match"] } == ["*"])

        // The new card is now a possible duplicate, so the old token gets a new preview.
        let again = try await setup.call("contacts_create_contact", confirmed)
        #expect(again.structured?["status"] == "changed")
        #expect(again.preview?["possibleDuplicates"] == [["id": .string(id), "name": "Sam Smith"]])
        #expect(setup.book.puts.count == 1)

        let audit = try #require(setup.tester.audits.first)
        #expect(setup.tester.audits.count == 1)
        #expect(audit["tool"] == "contacts_create_contact")
        #expect(audit["outcome"] == "done")
        #expect(
            audit["target"] == ["name": "Sam Smith", "addressBookId": "card", "contactId": .string(id)])
        let log = setup.tester.logged.joined()
        for secret in ["widgets.example", "7700", "Line one", "Leeds"] { #expect(!log.contains(secret)) }
        #expect(!setup.tester.logHoldsCredentials)
    }

    @Test func previewsEachChangeThenSavesWithIfMatch() async throws {
        let setup = try Setup()
        let arguments: JSONObject = [
            "contactId": "card/jane.vcf", "given": "Janet", "nickname": .null,
            "phones": [["label": "Studio", "value": "020 7946 0000"]],
        ]
        let (preview, done) = try await setup.tester.confirm("contacts_update_contact", arguments)
        let shown = try #require(preview.preview)
        #expect(shown["action"] == "update contact")
        #expect(shown["name"] == "Dr Jane Q Doe")
        #expect(shown["version"] == "\"etag-1\"")
        #expect(
            shown["changes"]?.objectValue?.keys == ["name", "structuredName", "nickname", "phones"])
        #expect(shown["changes"]?["name"] == ["from": "Dr Jane Q Doe", "to": "Dr Janet Q Doe"])
        #expect(shown["changes"]?["nickname"] == ["from": "JD", "to": .null])

        #expect(done.structured?["status"] == "done")
        #expect(done.structured?["contact"]?["name"] == "Dr Janet Q Doe")
        #expect(setup.book.puts.map { $0.headers["If-Match"] } == ["\"etag-1\""])
        let stored = try #require(setup.book["jane.vcf"]?.data)
        for kept in ["item2.X-ABLabel:Studio", "item5.X-ABDATE", "PHOTO;", "UID:jane-uid"] {
            #expect(stored.contains(kept))
        }
        #expect(
            setup.tester.audits.first?["target"] == [
                "contactId": "card/jane.vcf", "name": "Dr Jane Q Doe",
                "fields": "name,structuredName,nickname,phones",
            ])
    }

    @Test func anEditSinceThePreviewGetsANewPreview() async throws {
        let setup = try Setup()
        var arguments: JSONObject = ["contactId": "card/bob.vcf", "jobTitle": "Builder"]
        let preview = try await setup.call("contacts_update_contact", arguments)
        setup.book["bob.vcf"]?.etag = "\"edited-on-iphone\""
        arguments["confirmToken"] = preview.structured?["confirmToken"]
        let result = try await setup.call("contacts_update_contact", arguments)
        #expect(result.structured?["status"] == "changed")
        #expect(result.preview?["version"] == "\"edited-on-iphone\"")
        #expect(setup.book.puts.isEmpty)
    }

    @Test func aTokenIsForItsOwnToolAndArguments() async throws {
        let setup = try Setup()
        let token = try await setup.call("contacts_create_contact", ["given": "Ann"])
            .structured?["confirmToken"]
        let otherArguments = try await setup.call(
            "contacts_create_contact", ["given": "Anne", "confirmToken": token])
        #expect(otherArguments.structured?["status"] == "changed")
        let otherTool = try await setup.call(
            "contacts_update_contact", ["contactId": "card/bob.vcf", "given": "Ann", "confirmToken": token])
        #expect(otherTool.isError)
        #expect(otherTool.text.contains("not valid"))
        #expect(setup.book.puts.isEmpty)
    }

    /// A PUT that answers but stores nothing, so the second preview is the same as the first.
    @Test func aTokenWorksOnce() async throws {
        let setup = try Setup(routes: [{ $0.method == "PUT" ? DAVResponse(status: 201) : nil }])
        let preview = try await setup.call("contacts_create_contact", ["given": "Ann"])
        let confirmed: JSONObject = [
            "given": "Ann", "confirmToken": preview.structured?["confirmToken"],
        ]
        #expect(try await setup.call("contacts_create_contact", confirmed).structured?["status"] == "done")
        let again = try await setup.call("contacts_create_contact", confirmed)
        #expect(again.text.contains("already been used"))
        #expect(setup.book.puts.count == 1)
    }

    @Test func refusesNoOpUpdatesAndGroups() async throws {
        let setup = try Setup()
        let cases: [(JSONObject, String)] = [
            (["contactId": "card/bob.vcf"], "Nothing to change: pass at least one field to update."),
            (
                ["contactId": "card/bob.vcf", "given": "Bob"],
                "Nothing to change: the contact already has those values."
            ),
            (
                ["contactId": "card/group.vcf", "given": "X"],
                "No contact with id card/group.vcf. Use contacts_search_contacts to find ids."
            ),
            (["contactId": "card/../x.vcf", "given": "X"], "Invalid contact id: card/../x.vcf"),
        ]
        for (arguments, message) in cases {
            #expect(try await setup.call("contacts_update_contact", arguments).text == message)
        }
        #expect(setup.book.puts.isEmpty)
    }

    @Test func reportsRejectedCredentialsOnTheWriteItself() async throws {
        let setup = try Setup(routes: [{ $0.method == "PUT" ? DAVResponse(status: 401) : nil }])
        let (_, done) = try await setup.tester.confirm("contacts_create_contact", ["given": "Zed"])
        #expect(done.isError)
        #expect(setup.tester.authFailures == 1)
        #expect(setup.tester.audits.first?["outcome"] == "failed")
        #expect(!setup.tester.logHoldsCredentials)
    }

    @Test(
        arguments: [
            ["given": "A;B"], ["given": "Line\nbreak"], ["given": "bell\u{7}"], ["given": .null],
            ["family": .string(String(repeating: "x", count: 101))],
            ["given": "A", "emails": [["value": "not an email"]]],
            ["given": "A", "emails": [["label": "a;b", "value": "a@b.example"]]],
            ["given": "A", "emails": .array(Array(repeating: ["value": "a@b.example"], count: 21))],
            ["given": "A", "phones": [["value": "123;456"]]],
            ["given": "A", "urls": [["value": "javascript:alert(1)"]]],
            ["given": "A", "urls": [["value": "https://"]]],
            ["given": "A", "urls": [["value": "https://a.example/x,y"]]],
            ["given": "A", "addresses": [["street": "a;b"]]],
            ["given": "A", "birthday": "2023-02-30"], ["given": "A", "birthday": "12/05/1990"],
            ["given": "A", "birthday": "--02-30"], ["given": "A", "note": "bell\u{7}"],
        ] as [JSONObject])
    func checksFieldsBeforeContactingICloud(arguments: JSONObject) async throws {
        let setup = try Setup()
        let output = try await setup.call("contacts_create_contact", arguments)
        #expect(output.isError)
        #expect(output.text.hasPrefix("Input validation error"))
        #expect(setup.book.requests.isEmpty)
    }

    @Test(
        arguments: [
            ["given": "A", "birthday": "--02-29"], ["given": "A", "birthday": "2024-02-29"],
            ["given": "A", "note": "tab\tand\r\nbreaks"], ["given": "Zoë 👩‍👩‍👧"],
            ["given": "A", "urls": [["value": "http://example.com:8080/a?b=c#d"]]],
        ] as [JSONObject])
    func acceptsFieldsAtTheEdges(arguments: JSONObject) async throws {
        #expect(try await Setup().call("contacts_create_contact", arguments).isError == false)
    }
}
