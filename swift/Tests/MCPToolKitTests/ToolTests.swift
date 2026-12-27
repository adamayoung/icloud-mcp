import Foundation
import ICloudCore
import JSONKit
import ServerSupport
import Synchronization
import TestSupport
import Testing
import ToolTestSupport

@testable import MCPToolKit

final class NoteStore: Sendable {
    private struct State {
        var text: String? = "old"
        var writes = 0
        var failure: (any Error)?
    }
    private let state = Mutex(State())

    var text: String? { state.withLock { $0.text } }
    var writes: Int { state.withLock { $0.writes } }
    var failure: (any Error)? {
        get { state.withLock { $0.failure } }
        set { state.withLock { $0.failure = newValue } }
    }

    func set(_ text: String?) throws {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.text = text
            state.writes += 1
        }
    }
}

extension ToolOutput {
    var text: String { if case .text(let text) = content.first { text } else { "" } }
}

@Suite struct ArgumentTests {
    let tester = ToolTester(SampleTools(store: NoteStore()))

    @Test func givesHandlersTypedValuesAndDefaults() async throws {
        let output = try await tester.call(
            "sample_search",
            [
                "query": "x", "mode": "slow", "limit": 5.0, "unknown": 1,
                "entries": [["value": " a\u{a0}"], ["label": "l", "value": ""]],
            ])
        #expect(!output.isError)
        #expect(
            output.structured
                == [
                    "query": "x", "limit": 5, "since": .null, "mode": "slow",
                    "entries": [["label": .null, "value": "a"], ["label": "l", "value": ""]],
                ])
        #expect(try JSON(parsing: output.text) == output.structured?.json)
        #expect(try await tester.call("sample_search", ["query": "x"]).structured?["limit"] == 20)
    }

    /// The words the TypeScript server uses.
    @Test(
        arguments: [
            ([:], "query: Invalid input: expected string, received undefined"),
            (["query": 7], "query: Invalid input: expected string, received number"),
            (
                ["query": "", "limit": 1.5],
                "query: Too small: expected string to have >=1 characters, limit: Invalid input: expected int, received number"
            ),
            (
                ["query": "\u{1F389}\u{1F389}\u{1F389}"],
                "query: Too big: expected string to have <=5 characters"
            ),
            (["query": "x", "limit": 0], "limit: Too small: expected number to be >=1"),
            (["query": "x", "limit": 51], "limit: Too big: expected number to be <=50"),
            (["query": "x", "limit": .null], "limit: Invalid input: expected number, received null"),
            (["query": "x", "since": "2026-02-29"], "since: Invalid ISO date"),
            (["query": "x", "since": "2026-02-28\n"], "since: Invalid ISO date"),
            (["query": "x", "people": ["a@example.com", "q"]], "people.1: Invalid email address"),
            (["query": "x", "people": []], "people: Too small: expected array to have >=1 items"),
            (
                ["query": "x", "people": ["a", "b", "c"]], "people: Too big: expected array to have <=2 items"
            ),
            (["query": "x", "mode": "z"], #"mode: Invalid option: expected one of "fast"|"slow""#),
            (
                ["query": "x", "entries": [[:]]],
                "entries.0.value: Invalid input: expected string, received undefined"
            ),
            (["query": "x", "entries": [1]], "entries.0: Invalid input: expected object, received number"),
        ] as [(JSONObject, String)])
    func explainsWhatIsWrong(arguments: JSONObject, message: String) async throws {
        let output = try await tester.call("sample_search", arguments)
        #expect(output.isError)
        #expect(output.text == "Input validation error: Invalid arguments for tool sample_search: \(message)")
    }

    @Test func aParameterTheToolDoesNotListIsAnErrorAndNotACrash() async throws {
        let output = try await tester.call("sample_undeclared", ["query": "x"])
        #expect(output.isError)
        #expect(tester.logged.contains { $0.contains("NotDeclared") })
    }

    @Test func patternsMatchTheWholeTextByCodePoint() async throws {
        let line = SchemaType.string(pattern: #"^\P{Cc}*$"#)
        func problems(_ text: String) -> [String] {
            var report = ArgumentReport()
            _ = line.read(.string(text), &report)
            return report.problems
        }
        #expect(problems("caf\u{e9} \u{1F468}\u{200d}\u{1F469}").isEmpty)
        #expect(problems("a\r\nb") == [#"Invalid string: must match pattern /^\P{Cc}*$/"#])
        #expect(problems("a\n").count == 1)
    }

    @Test func refinementsAddToTheOtherProblems() {
        let type = SchemaType.string(max: 2).refined("Must not contain ;") { !$0.contains(";") }
        var report = ArgumentReport()
        _ = type.read("a;b", &report)
        #expect(report.problems == ["Too big: expected string to have <=2 characters", "Must not contain ;"])
    }
}

@Suite struct ListingTests {
    /// The toolkit can say everything the TypeScript tools say, checked on the ones that use most of it.
    @Test func matchesTheTypeScriptSchemas() throws {
        let eventID = Parameter.required(
            "eventId", .string(max: 600), "The event id from calendar_list_events.")
        let golden = try #require(try GoldenTools.listing(of: "calendar_update_event"))
        let properties = golden["inputSchema"]?["properties"]
        #expect(eventID.schema.json == properties?["eventId"])
        #expect(
            Parameter.clearable("location", .string(max: 1000), "New location; null clears it.").schema.json
                == properties?["location"])
        #expect(ToolDefinition.confirmToken.schema.json == properties?["confirmToken"])
        #expect(
            Parameter.optional(
                "myEmails", .array(of: .email(max: 254), max: 20),
                "Other addresses that are you, if you organized the event under one that isn’t on your iCloud "
                    + "account (e.g. a custom domain)."
            ).schema.json == properties?["myEmails"])

        let trash = ToolDefinition.write(
            "mail_trash_message", title: "Move a message to Trash",
            description:
                "Move one message to Trash (\"Deleted Messages\"), where it can be recovered. Mail is "
                + "never permanently deleted: nothing can empty Trash or delete from it. Two steps: without "
                + "confirmToken it returns a preview and a confirmToken and changes nothing.",
            destructive: true,
            parameters: [
                Parameter.required(
                    "folder", .string(min: 1, max: 512),
                    "Folder path exactly as returned by mail_list_folders, e.g. \"INBOX\" or \"Sent Messages\"."
                ),
                Parameter.required(
                    "uid", .positiveInteger,
                    "Message UID within the folder, as returned by mail_search_messages."),
            ]
        ) { _, context in
            try await context.confirm(plan: {}, preview: { [:] }, commit: { [:] }, audit: { _, _ in [:] })
        }
        #expect(try trash.listing.json == GoldenTools.listing(of: "mail_trash_message"))

        let folders = try #require(try GoldenTools.listing(of: "mail_list_folders"))
        let list = ToolDefinition.read(
            "mail_list_folders", title: "List mail folders",
            description: folders["description"]?.stringValue ?? ""
        ) { _, _ in .json([:]) }
        #expect(list.listing.json == folders)
    }

    @Test func theSharedPatternsAreTheOnesInTheSchemas() throws {
        let search = try #require(try GoldenTools.listing(of: "mail_search_messages"))
        #expect(
            Parameter.optional("since", .day, "Received on or after this day (YYYY-MM-DD).").schema.json
                == search["inputSchema"]?["properties"]?["since"])
    }
}

@Suite struct WriteTests {
    let store = NoteStore()
    let tester: ToolTester

    init() { tester = ToolTester(SampleTools(store: store)) }

    @Test func previewsThenCommitsOnce() async throws {
        let (preview, done) = try await tester.confirm("sample_edit", ["text": "new"])
        #expect(
            preview.structured
                == [
                    "status": "preview", "preview": ["from": "old", "to": "new"], "confirmToken": "token-1",
                    "expiresAt": "2027-01-15T08:00:00.000Z",
                    "next": .string(
                        "Nothing has changed yet. Show this preview to the user. If they agree, call "
                            + "sample_edit again with the same arguments plus this confirmToken."),
                ])
        #expect(done.structured == ["status": "done", "text": "new"])
        #expect(store.writes == 1)
        #expect(tester.audits.count == 1)
        #expect(tester.audits.first?["outcome"] == "done")
        #expect(tester.audits.first?["target"] == ["text": "new", "worked": true])
        #expect(tester.audits.first?["client"] == ["auth": "basic"])
    }

    @Test func changesNothingWithoutAToken() async throws {
        _ = try await tester.call("sample_edit", ["text": "new"])
        #expect(store.writes == 0)
        #expect(tester.audits.isEmpty)
    }

    @Test func otherArgumentsOrAChangedItemGetANewPreview() async throws {
        _ = try await tester.call("sample_edit", ["text": "new"])
        let other = try await tester.call("sample_edit", ["text": "other", "confirmToken": "token-1"])
        #expect(other.structured?["status"] == "changed")
        #expect(other.structured?["note"] != nil)

        try store.set("edited meanwhile")
        let stale = try await tester.call("sample_edit", ["text": "new", "confirmToken": "token-1"])
        #expect(stale.structured?["status"] == "changed")
        #expect(stale.structured?["preview"]?["from"] == "edited meanwhile")
        #expect(store.writes == 1)
    }

    @Test func leavingADefaultOutOrGivingItIsTheSameCall() async throws {
        _ = try await tester.call("sample_edit", ["text": .null])
        let done = try await tester.call(
            "sample_edit", ["loud": false, "confirmToken": "token-1", "text": .null])
        #expect(done.structured == ["status": "done", "text": .null])
    }

    @Test func refusedTokensSayWhyAndChangeNothing() async throws {
        let again = "Nothing was changed. Call sample_edit again without confirmToken to get a new preview."
        let forged = try await tester.call("sample_edit", ["text": "new", "confirmToken": "x"])
        #expect(forged.isError)
        #expect(forged.text == "That confirmToken is not valid for this action or account. \(again)")

        _ = try await tester.call("sample_edit", ["text": "new"])
        tester.confirmations.expireAll()
        let expired = try await tester.call("sample_edit", ["text": "new", "confirmToken": "token-1"])
        #expect(expired.text == "That confirmToken has expired. \(again)")
        #expect(store.writes == 0)
    }

    @Test func aTokenWorksOnceEvenWhenTheStateIsTheSameAgain() async throws {
        _ = try await tester.confirm("sample_edit", ["text": "new"])
        try store.set("old")
        let again = try await tester.call("sample_edit", ["text": "new", "confirmToken": "token-1"])
        #expect(again.isError)
        #expect(again.text.hasPrefix("That confirmToken has already been used."))
        #expect(store.text == "old")
    }

    @Test func aFailedCommitIsAudited() async throws {
        store.failure = ICloudError.unconfirmedWrite("It may have been changed.")
        let (_, done) = try await tester.confirm("sample_edit", ["text": "new"])
        #expect(done.isError)
        #expect(done.text == "It may have been changed.")
        #expect(tester.audits.first?["outcome"] == "failed")
        #expect(tester.audits.first?["target"]?["worked"] == false)
    }

    @Test func aStartedCommitOutlivesItsRequest() async throws {
        let gate = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let finished = Mutex(false)
        let context = ToolContext(
            credentials: try AppleCredentials(appleID: "a", appPassword: "b"), logger: ServerLogger { _ in },
            confirmations: tester.confirmations, onAuthFailure: {})
        let claim = ConfirmClaim(
            binding: bindingHash(["tool": "t", "args": [:], "preview": [:]]), id: "token-1",
            expiresAt: .distantFuture)
        _ = tester.confirmations.issue(tool: "t", binding: claim.binding)
        let write = WriteContext(request: context, tool: "t", arguments: [:], claim: claim)
        let call = Task {
            try await write.confirm(
                plan: {}, preview: { [:] },
                commit: {
                    started.continuation.finish()
                    for await _ in gate.stream {}
                    finished.withLock { $0 = !Task.isCancelled }
                    return [:]
                },
                audit: { _, _ in [:] })
        }
        for await _ in started.stream {}
        call.cancel()
        gate.continuation.finish()
        _ = try await call.value
        #expect(finished.withLock { $0 })
    }

    @Test func bindingHashesMatchTheTypeScriptServer() throws {
        struct Hashes: Decodable {
            struct Binding: Decodable {
                var value: JSON
                var hash: String
            }
            var binding: [Binding]
        }
        let data = try Data(contentsOf: RepoPaths.fixtures.appending(path: "tokens/hashes.json"))
        for item in try JSONDecoder().decode(Hashes.self, from: data).binding {
            #expect(bindingHash(item.value) == item.hash)
        }
    }
}

@Suite struct ErrorTests {
    let store = NoteStore()
    let tester: ToolTester

    init() { tester = ToolTester(SampleTools(store: store)) }

    @Test(arguments: [
        (ICloudError.notFound("No such note."), "No such note."),
        (.refused("Not yours."), "Not yours."),
        (.changedSincePreview("Edited."), "Edited."),
        (.limitExceeded("Too big."), "Too big."),
        (.unavailable(.init(status: 503)), "Could not reach iCloud. Try again in a moment."),
        (.unavailable(.init(status: 418)), "Short and stout."),
        (
            .authenticationRejected,
            "iCloud rejected the Apple ID or app-specific password. Check both and try again."
        ),
    ])
    func iCloudErrorsBecomeAnswers(error: ICloudError, message: String) async throws {
        store.failure = error
        let output = try await tester.call("sample_fail")
        #expect(output.isError)
        #expect(output.text == message)
        #expect(tester.authFailures == (error == .authenticationRejected ? 1 : 0))
    }

    @Test func unexpectedErrorsAreLoggedWithoutTheirText() async throws {
        struct Leaky: Error { let detail = ToolTester.appPassword }
        store.failure = Leaky()
        let output = try await tester.call("sample_fail")
        #expect(output.text == "The request failed unexpectedly. Try again in a moment.")
        #expect(tester.logged.contains { $0.contains("Leaky") })
        #expect(!tester.logHoldsCredentials)
    }

    @Test func unknownToolsAreNotCalls() async throws {
        await #expect(throws: ToolRegistry.UnknownTool(name: "nope")) { try await tester.call("nope") }
    }

    @Test func callsAreCountedAfterTheirArgumentsAreChecked() async throws {
        let limiter = ToolCallLimiter(windows: [.read: [.perMinute(1)], .write: [.perMinute(1)]])
        let context = ToolContext(
            credentials: try AppleCredentials(appleID: "a", appPassword: "b"), logger: ServerLogger { _ in },
            confirmations: FakeConfirmations(), onAuthFailure: {})
        func call(_ name: String, _ arguments: JSONObject) async throws -> ToolOutput {
            try await tester.registry.call(name, arguments: arguments, context: context, limiter: limiter)
        }
        #expect(try await call("sample_search", [:]).isError)
        #expect(try await !call("sample_search", ["query": "x"]).isError)
        #expect(try await call("sample_search", ["query": "x"]).text.hasPrefix("Rate limit reached"))
        // A preview counts as a write.
        #expect(try await !call("sample_edit", ["text": "x"]).isError)
        #expect(try await call("sample_edit", ["text": "x"]).text.contains("1 write tool calls per minute"))
    }
}
