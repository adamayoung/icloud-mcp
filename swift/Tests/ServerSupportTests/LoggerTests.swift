import Foundation
import JSONKit
import ServerSupport
import Synchronization
import Testing

/// Keeps what is logged.
final class Lines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func add(_ line: String) { lines.withLock { $0.append(line) } }
}

@Suite struct LoggerTests {
    let lines = Lines()
    let time = Date(timeIntervalSince1970: 1_798_372_800.123)

    func logger(_ level: ServerLogger.Level = .info) -> ServerLogger {
        ServerLogger(level: level, sink: lines.add, now: { [time] in time })
    }

    @Test func writesTheSameLinesAsTheTypeScriptServer() {
        logger().adding(["requestId": "r1"]).info("request", ["status": 200, "path": "/mcp", "left": nil])
        #expect(
            lines.all == [
                #"{"time":"2026-12-27T12:00:00.123Z","level":"info","msg":"request","requestId":"r1","status":200,"path":"/mcp"}"#
            ])
    }

    @Test func dropsWhatIsBelowItsLevel() {
        logger(.warn).info("no")
        logger(.warn).error("yes")
        logger(.silent).error("no")
        #expect(lines.all.count == 1)
        #expect(ServerLogger.Level(name: "debug") == .debug)
        #expect(ServerLogger.Level(name: "loud") == nil)
    }

    @Test func errorsAreLabelledWithoutTheirText() {
        struct Leaky: Error { let text = "secret" }
        #expect(ServerLogger.label(Leaky()).text.contains("secret") == false)
    }

    @Test(arguments: [
        (0.0, "1970-01-01T00:00:00.000Z"), (1.0005, "1970-01-01T00:00:01.001Z"),
        (0.9996, "1970-01-01T00:00:01.000Z"),
    ])
    func timesAreWrittenAsJavaScriptWritesThem(seconds: Double, text: String) {
        #expect(Date(timeIntervalSince1970: seconds).iso8601Milliseconds == text)
    }

    @Test func auditLinesHoldFlatShortLabels() throws {
        AuditEvent(
            tool: "mail_flag_message", outcome: .done, client: .oauth(id: "abc", name: "Claude"),
            target: [
                "folder": "INBOX", "uid": 7, "none": .null,
                "subject": .string("a\r\nb" + String(repeating: "x", count: 200)),
                "people": ["me@example.com"], "body": ["text": "private"],
            ]
        ).write(to: logger())
        let line = try JSON(parsing: try #require(lines.all.first))
        #expect(line["audit"] == "write")
        #expect(line["client"] == ["auth": "oauth", "id": "abc", "name": "Claude"])
        #expect(
            line["target"]
                == [
                    "folder": "INBOX", "uid": 7, "none": .null,
                    "subject": .string("a b" + String(repeating: "x", count: 116) + "…"),
                ])
    }
}
