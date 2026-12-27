public import Foundation
public import JSONKit
import Synchronization

/// Writes one JSON object per line. The only way server code logs.
///
/// It never logs request headers or bodies on its own. Credentials have no JSON form, so they cannot
/// be a field. Log an error with ``label(_:)``, which gives its type and never its text: messages from
/// sockets and libraries can quote what was sent.
public struct ServerLogger: Sendable {
    public enum Level: Int, Sendable, Comparable, CaseIterable {
        case debug, info, warn, error, silent

        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

        /// The name in the log and in `LOG_LEVEL`.
        public var name: String { "\(self)" }

        public init?(name: String) {
            guard let level = Self.allCases.first(where: { $0.name == name }) else { return nil }
            self = level
        }
    }

    private let level: Level
    private let bound: JSONObject
    private let now: @Sendable () -> Date
    private let sink: @Sendable (String) -> Void

    /// - Parameter sink: Where each line goes, without its newline. Standard output by default.
    public init(
        level: Level = .info,
        sink: @escaping @Sendable (String) -> Void = StandardOutput.write,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(level: level, bound: [:], now: now, sink: sink)
    }

    private init(
        level: Level,
        bound: JSONObject,
        now: @escaping @Sendable () -> Date,
        sink: @escaping @Sendable (String) -> Void
    ) {
        self.level = level
        self.bound = bound
        self.now = now
        self.sink = sink
    }

    /// A logger that adds `fields` to every line.
    public func adding(_ fields: JSONObject) -> ServerLogger {
        ServerLogger(level: level, bound: bound.merging(fields), now: now, sink: sink)
    }

    public func debug(_ message: String, _ fields: JSONObject = [:]) { log(.debug, message, fields) }
    public func info(_ message: String, _ fields: JSONObject = [:]) { log(.info, message, fields) }
    public func warn(_ message: String, _ fields: JSONObject = [:]) { log(.warn, message, fields) }
    public func error(_ message: String, _ fields: JSONObject = [:]) { log(.error, message, fields) }

    public func log(_ level: Level, _ message: String, _ fields: JSONObject = [:]) {
        guard level != .silent, level >= self.level else { return }
        let line: JSONObject = [
            "time": .string(now().iso8601Milliseconds), "level": .string(level.name), "msg": .string(message),
        ]
        sink(line.merging(bound).merging(fields).json.text)
    }

    /// What kind of error it was, without its text.
    public static func label(_ error: any Error) -> JSON {
        .string(String(reflecting: type(of: error)))
    }
}

/// Standard output, a whole line at a time however many tasks log at once.
public enum StandardOutput {
    private static let lock = Mutex(())

    public static let write: @Sendable (String) -> Void = { line in
        // A closed pipe means nobody is reading the log, which is no reason to stop serving.
        lock.withLock { _ in try? FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8)) }
    }
}

extension Date {
    /// The time in UTC with milliseconds, as JavaScript's `toISOString` writes it.
    public var iso8601Milliseconds: String {
        // Whole milliseconds first, so the formatter has no fraction left to round.
        let milliseconds = (timeIntervalSince1970 * 1000).rounded()
        let seconds = (milliseconds / 1000).rounded(.down)
        let fraction = Int(milliseconds - seconds * 1000)
        let digits = String(fraction)
        return Date(timeIntervalSince1970: seconds).formatted(.iso8601).dropLast()
            + "." + String(repeating: "0", count: 3 - digits.count) + digits + "Z"
    }
}
