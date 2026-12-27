import Foundation
import ICloudCore
import Testing

@testable import ICloudMail

/// What the client does when the server misbehaves. Each test plays the server from a script.
///
/// The rules being checked: a failure is reported as "iCloud could not be reached" with a short
/// code and never as a wrong password; a write that got no answer is reported as unconfirmed;
/// nothing is retried, replayed or reconnected; and the wait and the memory used are bounded.
struct BrokenServerTests {
    private static let account = try? AppleCredentials(
        appleID: "you@icloud.com", appPassword: "secret-app-password")

    private static func limits() -> IMAPConnection.Limits {
        var limits = IMAPConnection.Limits()
        limits.connect = .seconds(2)
        limits.greeting = .milliseconds(300)
        limits.command = .milliseconds(400)
        limits.logout = .milliseconds(200)
        limits.responseLine = 8 * 1024
        limits.literal = 4 * 1024
        limits.buffered = 256 * 1024
        return limits
    }

    private static func connector(_ server: ScriptedServer) -> ICloudMailConnector {
        ICloudMailConnector(
            host: "127.0.0.1", port: server.port, security: .plaintextForTests, limits: limits())
    }

    /// Runs `work`, expecting "could not reach iCloud" with this code, and never the credentials.
    private func expectUnavailable(
        _ code: String, sourceLocation: SourceLocation = #_sourceLocation, _ work: () async throws -> Void
    ) async {
        do {
            try await work()
            Issue.record("expected a failure", sourceLocation: sourceLocation)
        } catch {
            #expect(error as? ICloudError == .unavailable(.init(code: code)), sourceLocation: sourceLocation)
            expectNoCredentials(in: error, sourceLocation: sourceLocation)
        }
    }

    private func expectNoCredentials(in error: any Error, sourceLocation: SourceLocation = #_sourceLocation) {
        let text = "\(error) \(String(reflecting: error)) \(error.localizedDescription)"
        #expect(!text.contains("secret-app-password"), sourceLocation: sourceLocation)
        #expect(!text.contains("you@icloud.com"), sourceLocation: sourceLocation)
    }

    @Test func nothingListeningIsAConnectFailure() async throws {
        let nothing = try RefusingPort()
        let account = try #require(Self.account)
        let connector = ICloudMailConnector(
            host: "127.0.0.1", port: nothing.port, security: .plaintextForTests, limits: Self.limits())
        await expectUnavailable("CONNECT_FAILED") { try await connector.verifyLogin(account) }
        withExtendedLifetime(nothing) {}
    }

    @Test func silentServerTimesOutAtTheGreeting() async throws {
        let server = try ScriptedServer { peer in _ = peer.readLine() }
        defer { server.stop() }
        let account = try #require(Self.account)
        let clock = ContinuousClock()
        let started = clock.now
        await expectUnavailable("TIMEOUT") { try await Self.connector(server).verifyLogin(account) }
        #expect(clock.now - started < .seconds(3))
        // The password was never sent to a server that did not greet.
        #expect(server.received.isEmpty)
    }

    @Test func droppedDuringLoginIsNotAWrongPassword() async throws {
        let server = try ScriptedServer { peer in
            peer.send("* OK ready\r\n")
            _ = peer.readLine()
        }
        defer { server.stop() }
        let account = try #require(Self.account)
        await expectUnavailable("CONNECTION_CLOSED") { try await Self.connector(server).verifyLogin(account) }
        #expect(server.connections == 1)
    }

    @Test func rejectedLoginIsReportedAndBusyServerIsNot() async throws {
        let rejecting = try ScriptedServer { peer in
            peer.send("* OK ready\r\n")
            guard let login = peer.command() else { return }
            peer.send("\(login.tag) NO [AUTHENTICATIONFAILED] Authentication failed\r\n")
            _ = peer.readLine()
        }
        defer { rejecting.stop() }
        let account = try #require(Self.account)
        await #expect(throws: ICloudError.authenticationRejected) {
            try await Self.connector(rejecting).verifyLogin(account)
        }

        let busy = try ScriptedServer { peer in
            peer.send("* OK ready\r\n")
            guard let login = peer.command() else { return }
            peer.send("\(login.tag) NO [UNAVAILABLE] Try again later\r\n")
            _ = peer.readLine()
        }
        defer { busy.stop() }
        await expectUnavailable("LOGIN_UNAVAILABLE") { try await Self.connector(busy).verifyLogin(account) }
    }

    @Test func unansweredCommandTimesOutAndTheConnectionIsNotUsedAgain() async throws {
        let server = try ScriptedServer { peer in
            guard peer.logIn() else { return }
            // Reads everything, answers nothing.
            while peer.readLine() != nil {}
        }
        defer { server.stop() }
        let account = try #require(Self.account)
        let clock = ContinuousClock()
        let started = clock.now
        try await Self.connector(server).withReadSession(account) { session in
            await expectUnavailable("TIMEOUT") { _ = try await session.mailboxState(of: "INBOX") }
            let sent = server.received.count
            // The session is finished: later calls fail at once and send nothing.
            await expectUnavailable("TIMEOUT") { _ = try await session.folders() }
            #expect(server.received.count == sent)
        }
        #expect(clock.now - started < .seconds(3))
        #expect(server.connections == 1)
        #expect(server.received.filter { $0.contains("STATUS") }.count == 1)
    }

    @Test func nonsenseFromTheServerEndsTheSession() async throws {
        let server = try ScriptedServer { peer in
            guard peer.logIn() else { return }
            _ = peer.readLine()
            peer.send("this is not IMAP at all )(\r\n")
            _ = peer.readLine()
        }
        defer { server.stop() }
        let account = try #require(Self.account)
        try await Self.connector(server).withReadSession(account) { session in
            await expectUnavailable("BAD_RESPONSE") { _ = try await session.mailboxState(of: "INBOX") }
        }
        #expect(server.connections == 1)
    }

    @Test func oversizedLineIsRefusedNotBuffered() async throws {
        let server = try ScriptedServer { peer in
            guard peer.logIn() else { return }
            while let next = peer.command() {
                if next.rest.hasPrefix("UID SEARCH") {
                    // One endless line of matches, far past the limit.
                    peer.send("* SEARCH")
                    for uid in 1...200_000 { peer.send(" \(uid)") }
                    peer.send("\r\n\(next.tag) OK done\r\n")
                } else {
                    peer.send("\(next.tag) OK done\r\n")
                }
            }
        }
        defer { server.stop() }
        let account = try #require(Self.account)
        try await Self.connector(server).withReadSession(account) { session in
            await expectUnavailable("RESPONSE_TOO_LARGE") {
                _ = try await session.search(MailSearch(folder: "INBOX", limit: 5))
            }
        }
    }

    @Test func bodyLargerThanAskedForIsRefused() async throws {
        let server = try ScriptedServer { peer in
            guard peer.logIn() else { return }
            while let next = peer.command() {
                if next.rest.contains("BODYSTRUCTURE") {
                    peer.send(
                        "* 1 FETCH (UID 7 FLAGS () BODYSTRUCTURE (\"text\" \"plain\" (\"charset\" \"utf-8\") NIL NIL "
                            + "\"7bit\" 10 1 NIL NIL NIL NIL) ENVELOPE (NIL \"Hi\" NIL NIL NIL NIL NIL NIL NIL NIL) "
                            + "INTERNALDATE \"01-Dec-2026 10:00:00 +0000\" RFC822.SIZE 10)\r\n")
                    peer.send("\(next.tag) OK done\r\n")
                } else if next.rest.contains("BODY.PEEK[1]") {
                    // Asked for a few bytes, sends 8 MB.
                    let size = 8 * 1024 * 1024
                    peer.send("* 1 FETCH (UID 7 BODY[1]<0> {\(size)}\r\n")
                    let chunk = String(repeating: "x", count: 64 * 1024)
                    for _ in 0..<(size / chunk.utf8.count) { peer.send(chunk) }
                    peer.send(")\r\n\(next.tag) OK done\r\n")
                } else {
                    peer.send("\(next.tag) OK done\r\n")
                }
            }
        }
        defer { server.stop() }
        let account = try #require(Self.account)
        try await Self.connector(server).withReadSession(account) { session in
            await expectUnavailable("RESPONSE_TOO_LARGE") {
                _ = try await session.message(in: "INBOX", uid: 7, maxBodyCharacters: 100)
            }
        }
        // The fetch asked for the body without marking the message as read.
        #expect(server.received.contains { $0.contains("BODY.PEEK[1]") })
        #expect(!server.received.contains { $0.contains("BODY[") })
    }

    // MARK: Writes

    private static let ref = MessageRef(
        folder: "INBOX", uid: 7, uidValidity: 1, subject: "Hi", from: [], date: nil, seen: false,
        flagged: false,
        draft: false)

    /// A server that works until it sees a command starting with `dropOn`, then hangs up.
    private static func server(dropOn: String, capabilities: String = "IMAP4rev1 UIDPLUS") throws
        -> ScriptedServer
    {
        try ScriptedServer { peer in
            guard peer.logIn(capabilities: capabilities) else { return }
            while let next = peer.command() {
                if next.rest.hasPrefix(dropOn) { return }
                if next.rest.hasPrefix("SELECT") { peer.send("* OK [UIDVALIDITY 1] ok\r\n") }
                if next.rest.hasPrefix("UID COPY") {
                    peer.send("\(next.tag) OK [COPYUID 9 7 42] done\r\n")
                    continue
                }
                peer.send("\(next.tag) OK done\r\n")
            }
        }
    }

    @Test func aFlagChangeThatGotNoAnswerIsUnconfirmedAndNeverReplayed() async throws {
        let server = try Self.server(dropOn: "UID STORE")
        defer { server.stop() }
        let account = try #require(Self.account)
        do {
            try await Self.connector(server).withWriteSession(account) { session in
                try await session.setFlag(.flagged, on: true, for: Self.ref)
            }
            Issue.record("expected a failure")
        } catch let error as ICloudError {
            guard case .unconfirmedWrite = error else {
                Issue.record("expected unconfirmedWrite, got \(error)")
                return
            }
            expectNoCredentials(in: error)
        }
        // Sent once, on one connection. No reconnect, no second try.
        #expect(server.received.filter { $0.contains("UID STORE") }.count == 1)
        #expect(server.connections == 1)
    }

    @Test func aCopyThatGotNoAnswerRemovesNothing() async throws {
        let server = try Self.server(dropOn: "UID COPY")
        defer { server.stop() }
        let account = try #require(Self.account)
        do {
            _ = try await Self.connector(server).withWriteSession(account) { session in
                try await session.move(Self.ref, to: "Archive")
            }
            Issue.record("expected a failure")
        } catch let error as ICloudError {
            guard case .unconfirmedWrite = error else {
                Issue.record("expected unconfirmedWrite, got \(error)")
                return
            }
        }
        #expect(server.received.filter { $0.contains("UID COPY") }.count == 1)
        #expect(!server.received.contains { $0.contains("Deleted") || $0.contains("EXPUNGE") })
        #expect(server.connections == 1)
    }

    @Test func aCopyWithoutConfirmationRemovesNothing() async throws {
        // OK, but no COPYUID: the server has not said where the copy went.
        let server = try ScriptedServer { peer in
            guard peer.logIn() else { return }
            while let next = peer.command() {
                if next.rest.hasPrefix("SELECT") { peer.send("* OK [UIDVALIDITY 1] ok\r\n") }
                peer.send("\(next.tag) OK done\r\n")
            }
        }
        defer { server.stop() }
        let account = try #require(Self.account)
        do {
            _ = try await Self.connector(server).withWriteSession(account) { session in
                try await session.move(Self.ref, to: "Archive")
            }
            Issue.record("expected a failure")
        } catch let error as ICloudError {
            guard case .refused(let message) = error else {
                Issue.record("expected refused, got \(error)")
                return
            }
            #expect(message.contains("did not confirm the copy"))
        }
        #expect(!server.received.contains { $0.contains("Deleted") || $0.contains("EXPUNGE") })
    }

    @Test func theMoveRemovesOnlyTheOneCopiedMessage() async throws {
        let server = try Self.server(dropOn: "never")
        defer { server.stop() }
        let account = try #require(Self.account)
        let result = try await Self.connector(server).withWriteSession(account) { session in
            try await session.move(Self.ref, to: "Archive")
        }
        #expect(result == MailMoveResult(folder: "Archive", uid: 42))
        let commands = server.received.map { $0.split(separator: " ").dropFirst().joined(separator: " ") }
        #expect(
            commands.drop { !$0.hasPrefix("SELECT") } == [
                "SELECT \"INBOX\"", "UID COPY 7 \"Archive\"", "UID STORE 7 +FLAGS.SILENT (\\Deleted)",
                "UID EXPUNGE 7",
                "LOGOUT",
            ])
    }

    @Test func anExpungeThatGotNoAnswerIsUnconfirmedAndNotRepeated() async throws {
        let server = try Self.server(dropOn: "UID EXPUNGE")
        defer { server.stop() }
        let account = try #require(Self.account)
        do {
            _ = try await Self.connector(server).withWriteSession(account) { session in
                try await session.move(Self.ref, to: "Archive")
            }
            Issue.record("expected a failure")
        } catch let error as ICloudError {
            guard case .unconfirmedWrite = error else {
                Issue.record("expected unconfirmedWrite, got \(error) after \(server.received)")
                return
            }
        }
        #expect(server.received.filter { $0.contains("UID EXPUNGE") }.count == 1, "\(server.received)")
        #expect(server.received.filter { $0.contains("UID COPY") }.count == 1)
        #expect(server.connections == 1)
    }

    @Test func aRefusedExpungeTakesTheDeleteMarkOffAgain() async throws {
        let server = try ScriptedServer { peer in
            guard peer.logIn() else { return }
            while let next = peer.command() {
                if next.rest.hasPrefix("SELECT") { peer.send("* OK [UIDVALIDITY 1] ok\r\n") }
                if next.rest.hasPrefix("UID COPY") {
                    peer.send("\(next.tag) OK [COPYUID 9 7 42] done\r\n")
                } else if next.rest.hasPrefix("UID EXPUNGE") {
                    peer.send("\(next.tag) NO not now\r\n")
                } else {
                    peer.send("\(next.tag) OK done\r\n")
                }
            }
        }
        defer { server.stop() }
        let account = try #require(Self.account)
        await #expect(throws: ICloudError.self) {
            _ = try await Self.connector(server).withWriteSession(account) { session in
                try await session.move(Self.ref, to: "Archive")
            }
        }
        let stores = server.received.filter { $0.contains("UID STORE") }.map { String($0.drop { $0 != "U" }) }
        #expect(stores == ["UID STORE 7 +FLAGS.SILENT (\\Deleted)", "UID STORE 7 -FLAGS.SILENT (\\Deleted)"])
    }

    @Test func aDraftThatGotNoAnswerIsUnconfirmedAndSavedOnce() async throws {
        let server = try ScriptedServer { peer in
            guard peer.logIn(capabilities: "IMAP4rev1 UIDPLUS LITERAL+") else { return }
            while let next = peer.command() {
                if next.rest.hasPrefix("APPEND") { return }
                peer.send("\(next.tag) OK done\r\n")
            }
        }
        defer { server.stop() }
        let account = try #require(Self.account)
        let draft = MailDraft(
            from: "you@icloud.com", to: ["alex@example.com"], cc: [], bcc: [], subject: "Hi", body: "Hello",
            inReplyTo: nil, references: [])
        do {
            _ = try await Self.connector(server).withWriteSession(account) { session in
                try await session.saveDraft(draft, in: "Drafts")
            }
            Issue.record("expected a failure")
        } catch let error as ICloudError {
            guard case .unconfirmedWrite = error else {
                Issue.record("expected unconfirmedWrite, got \(error)")
                return
            }
        }
        #expect(server.received.filter { $0.contains("APPEND") }.count == 1)
        #expect(server.connections == 1)
    }
}
