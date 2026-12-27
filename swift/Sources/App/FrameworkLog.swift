import JSONKit
import Logging
import ServerSupport

/// Sends what the HTTP framework and other packages log through the server's logger, so every line is
/// JSON. Their metadata is dropped: it can quote a request.
struct FrameworkLog: LogHandler {
    let logger: ServerLogger
    let label: String
    var logLevel: Logger.Level = .warning
    var metadata: Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        logger.log(
            event.level >= .error ? .error : .warn,
            "framework",
            ["source": .string(label), "detail": .string(event.message.description)]
        )
    }
}
