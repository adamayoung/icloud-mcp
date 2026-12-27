import Foundation
import ICloudCore
import Testing

@testable import ICloudMail

/// The throwaway Dovecot that `scripts/mail-test-server.sh start` runs. Tests that need it are
/// skipped unless `ICLOUD_MAIL_TEST_IMAP` names it (CI sets it).
enum Dovecot {
    static let address: (host: String, port: Int)? = {
        guard let value = ProcessInfo.processInfo.environment["ICLOUD_MAIL_TEST_IMAP"] else { return nil }
        let parts = value.split(separator: ":")
        guard parts.count == 2, let port = Int(parts[1]) else { return nil }
        return (String(parts[0]), port)
    }()

    static var isRunning: Bool { address != nil }
    static let password = "test-app-password"

    /// A mailbox of its own for one test: the server makes an account for any name.
    static func newAccount() throws -> AppleCredentials {
        try AppleCredentials(
            appleID: "t\(UUID().uuidString.prefix(12).lowercased())@example.com", appPassword: password)
    }

    static func connector(limits: IMAPConnection.Limits = .init()) -> ICloudMailConnector {
        ICloudMailConnector(
            host: address?.host ?? "127.0.0.1", port: address?.port ?? 0, security: .plaintextForTests,
            limits: limits)
    }

    /// A second, independent IMAP client: sets the mailbox up and looks at what really happened.
    static func raw(_ account: AppleCredentials) throws -> RawIMAP {
        let raw = try RawIMAP(port: address?.port ?? 0)
        _ = try raw.command("LOGIN \"\(account.appleID)\" \"\(account.appPassword)\"")
        return raw
    }
}

/// IMAP typed by hand over a plain socket.
final class RawIMAP {
    struct Failed: Error { var answer: String }

    private let socket: TestSocket
    private var counter = 0

    init(port: Int) throws {
        socket = try TestSocket.connect(port: port)
        _ = socket.readLine()
    }

    /// Sends one command and returns the untagged lines of its answer. Throws unless it was OK.
    @discardableResult
    func command(_ text: String) throws -> [String] {
        counter += 1
        let tag = "r\(counter)"
        socket.send("\(tag) \(text)\r\n")
        var lines: [String] = []
        while let line = socket.readLine() {
            if line.hasPrefix("\(tag) ") {
                guard line.hasPrefix("\(tag) OK") else { throw Failed(answer: line) }
                return lines
            }
            lines.append(line)
        }
        throw Failed(answer: "connection closed")
    }

    /// Stores a message. Returns its UID.
    @discardableResult
    func append(_ message: String, to folder: String = "INBOX", flags: String = "") throws -> UInt32 {
        let bytes = Array(message.replacing("\r\n", with: "\n").replacing("\n", with: "\r\n").utf8)
        counter += 1
        let tag = "r\(counter)"
        socket.send("\(tag) APPEND \"\(folder)\" (\(flags)) {\(bytes.count)+}\r\n")
        socket.send(bytes)
        socket.send("\r\n")
        while let line = socket.readLine() {
            guard line.hasPrefix("\(tag) ") else { continue }
            guard let match = line.firstMatch(of: /APPENDUID \d+ (\d+)/), let uid = UInt32(match.1) else {
                throw Failed(answer: line)
            }
            return uid
        }
        throw Failed(answer: "connection closed")
    }

    /// The flags of one message, read without changing anything.
    func flags(of uid: UInt32, in folder: String) throws -> Set<String> {
        try command("EXAMINE \"\(folder)\"")
        let lines = try command("UID FETCH \(uid) (FLAGS)")
        guard let line = lines.first(where: { $0.contains("FLAGS (") }),
            let match = line.firstMatch(of: /FLAGS \(([^)]*)\)/)
        else { return [] }
        return Set(match.1.split(separator: " ").map(String.init))
    }

    /// The UIDs in a folder.
    func uids(in folder: String) throws -> [UInt32] {
        try command("EXAMINE \"\(folder)\"")
        let lines = try command("UID SEARCH ALL")
        return lines.first { $0.hasPrefix("* SEARCH") }?.split(separator: " ").compactMap { UInt32($0) } ?? []
    }

    func close() { socket.close() }
}
