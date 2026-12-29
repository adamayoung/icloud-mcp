import Foundation
import Subprocess

/// This server can't read PDFs because `pdftotext` (poppler-utils) isn't installed. It is a fault in
/// the deployment, not in the attachment.
public struct PDFReaderMissing: Error, Sendable, Equatable {
    public init() {}
}

/// Reads the text of a PDF with poppler's `pdftotext`.
///
/// PDFs come from strangers and parsers of them have a history of bugs, so it runs as a separate
/// program: no environment (the server's holds the token key), no open files or connections, no
/// arguments that depend on the sender, and limits on time, memory and output. The PDF goes in and
/// the text comes out through pipes, so nothing is written to disk.
struct PDFTextExtractor: Sendable {
    var program = "pdftotext"
    var timeLimit: Duration = .seconds(20)
    var maxOutputBytes = 32 * 1024 * 1024

    private static let maxMemoryKilobytes = 512 * 1024
    private static let commandNotFound: Int32 = 127

    /// Writing to a program that has already ended raises SIGPIPE, which would end this whole process.
    /// Ignoring it turns that into an ordinary write error. It is process-wide, and servers want it.
    private static let ignoreBrokenPipes: Void = { _ = signal(SIGPIPE, SIG_IGN) }()

    private enum Outcome {
        case finished(status: TerminationStatus, text: [UInt8], complaint: String)
        case timedOut
    }

    /// The text of each page.
    func pages(of data: Data) async throws -> [String] {
        switch try await run(data) {
        case .timedOut, .finished(.signaled, _, _):
            throw AttachmentError("The PDF is too complicated to read its text.")
        case .finished(.exited(0), let text, _):
            // Every page ends with a form feed.
            let pages = text.split(separator: UInt8(ascii: "\u{0C}"), omittingEmptySubsequences: false)
            return pages.dropLast().map { String(decoding: $0, as: UTF8.self) }
        case .finished(.exited(Self.commandNotFound), _, _):
            throw PDFReaderMissing()
        case .finished(_, _, let complaint):
            throw AttachmentError(
                complaint.localizedCaseInsensitiveContains("password")
                    ? "The PDF is password protected, so its text could not be read."
                    : "The PDF could not be read: it looks damaged or is not really a PDF.")
        }
    }

    private func run(_ data: Data) async throws -> Outcome {
        try await withThrowingTaskGroup(of: Outcome.self) { group in
            group.addTask { try await runProgram(data) }
            group.addTask {
                try await Task.sleep(for: timeLimit)
                return .timedOut
            }
            // Cancelling the other task kills the program.
            defer { group.cancelAll() }
            return try await group.next() ?? .timedOut
        }
    }

    private func runProgram(_ data: Data) async throws -> Outcome {
        Self.ignoreBrokenPipes
        // The shell sets limits that the program can't raise again, then becomes the program. macOS
        // has no memory limit to set, which only matters for development.
        let seconds = max(1, Int(timeLimit.components.seconds))
        let script = """
            ulimit -v \(Self.maxMemoryKilobytes) 2>/dev/null
            ulimit -t \(seconds) 2>/dev/null
            ulimit -c 0 2>/dev/null
            ulimit -f 0 2>/dev/null
            exec "$0" -enc UTF-8 - -
            """
        do {
            let result = try await Subprocess.run(
                .name("sh"),
                arguments: ["-c", script, program],
                environment: .custom([
                    "PATH": "/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin", "LC_ALL": "C.UTF-8",
                ]),
                input: ForgivingInput(data: data),
                output: .bytes(limit: maxOutputBytes),
                error: .sequence
            ) { execution in
                // Read to the end, or a PDF with thousands of faults would fill the pipe and hang.
                var start: [UInt8] = []
                for try await chunk in execution.standardError where start.count < 4096 {
                    start.append(contentsOf: chunk.withUnsafeBytes { Array($0.prefix(4096)) })
                }
                return String(decoding: start, as: UTF8.self)
            }
            return .finished(
                status: result.terminationStatus, text: result.standardOutput, complaint: result.closureResult
            )
        } catch let error as SubprocessError where error.code == .outputLimitExceeded {
            throw AttachmentError("The PDF holds too much text to read.")
        }
    }
}

/// Sends the data and doesn't mind if the program stops reading. A broken PDF makes it give up early,
/// and then its exit status says what went wrong, not the write that failed.
private struct ForgivingInput: InputProtocol {
    let data: Data

    func write(with writer: StandardInputWriter) async throws {
        do {
            _ = try await writer.write(data)
        } catch  where error.code == .failedToWriteToSubprocess {}
    }
}
