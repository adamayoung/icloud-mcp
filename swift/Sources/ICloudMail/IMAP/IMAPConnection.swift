import Foundation
import NIOCore
import NIOIMAP
import NIOIMAPCore
import NIOPosix
import NIOSSL
import Synchronization

/// One TCP connection to an IMAP server: connect, TLS, the greeting, then one command at a time.
///
/// There is deliberately very little here. A connection is opened for one tool call and closed
/// when it ends. It never reconnects and never sends a command twice: once anything goes wrong
/// (a timeout, a dropped socket, a response that cannot be parsed, a response that is too big) it
/// is failed for good, and every later command throws without touching the network. So a write
/// that got no answer can never be replayed by this layer.
final class IMAPConnection: Sendable {
    /// How the connection is secured. Release builds only ever use `.tls`.
    enum Security: Sendable {
        /// Implicit TLS with the system's trust roots and hostname verification.
        case tls
        #if DEBUG
            /// No TLS, for a test server on this machine.
            case plaintextForTests
        #endif
    }

    struct Limits: Sendable {
        /// Longest wait for the TCP and TLS handshakes.
        var connect: Duration = .seconds(15)
        /// Longest wait for the greeting.
        var greeting: Duration = .seconds(10)
        /// Longest wait for a command's tagged answer, and so for everything it sends before it.
        var command: Duration = .seconds(60)
        /// Longest wait for LOGOUT. The connection is closed anyway.
        var logout: Duration = .seconds(3)
        /// Longest single response line the parser will buffer. A SEARCH answer that lists
        /// thousands of UIDs, or the structure of a message with dozens of parts, is one line.
        var responseLine = 1024 * 1024
        /// Longest literal that is not message content (a subject or a name sent as a literal).
        var literal = 256 * 1024
        /// Most response data waiting to be read. Body bytes are read as they arrive, so a
        /// well-behaved exchange stays far below this.
        var buffered = 64 * 1024 * 1024
    }

    typealias Channel = NIOAsyncChannel<Response, IMAPClientHandler.OutboundIn>

    private let inbox: Inbox
    private let outbound: NIOAsyncChannelOutboundWriter<IMAPClientHandler.OutboundIn>
    private let limits: Limits
    private let nextTag = Atomic<Int>(1)
    /// Finishing this ends the task that holds the socket open.
    private let release: AsyncStream<Never>.Continuation
    private let lifetime: Task<Void, Never>

    private init(
        inbox: Inbox, outbound: NIOAsyncChannelOutboundWriter<IMAPClientHandler.OutboundIn>, limits: Limits,
        release: AsyncStream<Never>.Continuation, lifetime: Task<Void, Never>
    ) {
        self.inbox = inbox
        self.outbound = outbound
        self.limits = limits
        self.release = release
        self.lifetime = lifetime
    }

    /// Connects and waits for the greeting. The caller must call ``close()`` when it is done.
    static func open(
        host: String, port: Int, security: Security, limits: Limits = Limits()
    ) async throws -> (connection: IMAPConnection, greeting: UntaggedStatus) {
        let channel: Channel
        do {
            channel = try await connect(host: host, port: port, security: security, limits: limits)
        } catch {
            throw IMAPFailure.noAnswer(code: code(for: error, fallback: "CONNECT_FAILED"))
        }
        // A failed connection is closed at once, so a write that is stuck fails too.
        let inbox = Inbox(limit: limits.buffered) { channel.channel.close(promise: nil) }
        let (released, release) = AsyncStream<Never>.makeStream()
        let (writers, writer) = AsyncStream<NIOAsyncChannelOutboundWriter<IMAPClientHandler.OutboundIn>>
            .makeStream()
        // `executeThenClose` closes the socket when its closure ends, whichever way it ends. This
        // task keeps it open until `close()`, or until the server hangs up.
        let lifetime = Task {
            do {
                try await channel.executeThenClose { inbound, outbound in
                    writer.yield(outbound)
                    writer.finish()
                    await withTaskGroup(of: Void.self) { group in
                        group.addTask {
                            do {
                                for try await response in inbound { inbox.deliver(response) }
                                inbox.fail(.noAnswer(code: "CONNECTION_CLOSED"))
                            } catch {
                                inbox.fail(.noAnswer(code: code(for: error, fallback: "CONNECTION_FAILED")))
                            }
                        }
                        group.addTask { for await _ in released {} }
                        await group.next()
                        group.cancelAll()
                    }
                }
            } catch {
                inbox.fail(.noAnswer(code: code(for: error, fallback: "CONNECTION_FAILED")))
            }
            inbox.fail(.noAnswer(code: "CONNECTION_CLOSED"))
            writer.finish()
        }
        var outbound: NIOAsyncChannelOutboundWriter<IMAPClientHandler.OutboundIn>?
        for await value in writers { outbound = value }
        guard let outbound else {
            release.finish()
            throw inbox.failure ?? IMAPFailure.noAnswer(code: "CONNECT_FAILED")
        }
        let connection = IMAPConnection(
            inbox: inbox, outbound: outbound, limits: limits, release: release, lifetime: lifetime)
        do {
            return (connection, try await connection.greeting())
        } catch {
            await connection.close()
            throw error
        }
    }

    /// Closes the socket and waits until it is closed. Safe to call twice.
    func close() async {
        inbox.fail(.noAnswer(code: "CLOSED"))
        release.finish()
        await lifetime.value
    }

    private static func connect(host: String, port: Int, security: Security, limits: Limits) async throws
        -> Channel
    {
        let tls: NIOSSLContext?
        switch security {
        case .tls: tls = try NIOSSLContext(configuration: .clientDefault)
        #if DEBUG
            case .plaintextForTests: tls = nil
        #endif
        }
        let seconds = Int64(limits.connect.components.seconds)
        return try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(seconds))
            .connect(host: host, port: port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let tls {
                        try channel.pipeline.syncOperations.addHandler(
                            NIOSSLClientHandler(context: tls, serverHostname: host))
                    }
                    try channel.pipeline.syncOperations.addHandler(
                        IMAPClientHandler(
                            parserOptions: ResponseParser.Options(
                                bufferLimit: limits.responseLine, literalSizeLimit: limits.literal),
                            maximumBufferSize: limits.responseLine))
                    return try Channel(wrappingChannelSynchronously: channel)
                }
            }
    }

    /// A short code for the log that says what kind of failure it was. Never the error's text,
    /// which can quote what the server sent.
    private static func code(for error: any Error, fallback: String) -> String {
        if let failure = error as? IMAPFailure, case .noAnswer(let code) = failure { return code }
        if error is NIOSSLError || error is BoringSSLError { return "TLS_FAILED" }
        if error is NIOConnectionError { return "CONNECT_FAILED" }
        if let channel = error as? ChannelError, case .connectTimeout = channel { return "CONNECT_TIMEOUT" }
        if error is IMAPDecoderError || error is ParserError || error is TooMuchRecursion {
            return "BAD_RESPONSE"
        }
        if error is NIOTooManyBytesError || error is ByteToMessageDecoderError.PayloadTooLargeError
            || error is ExceededMaximumMessageAttributesError || error is ExceededMaximumBodySizeError
            || error is ExceededLiteralSizeLimitError
        {
            return "RESPONSE_TOO_LARGE"
        }
        if error is CancellationError { return "CANCELLED" }
        return fallback
    }

    private func greeting() async throws -> UntaggedStatus {
        let first = try await withDeadline(limits.greeting) { try await self.inbox.next() }
        guard case .untagged(.conditionalState(let status)) = first else {
            inbox.fail(.noAnswer(code: "BAD_GREETING"))
            throw IMAPFailure.noAnswer(code: "BAD_GREETING")
        }
        if case .bye = status {
            inbox.fail(.noAnswer(code: "SERVER_BYE"))
            throw IMAPFailure.noAnswer(code: "SERVER_BYE")
        }
        return status
    }

    /// Sends one command and reads up to its tagged answer, handing every response before that
    /// to `onResponse`. NO and BAD are returned, not thrown: the caller knows what they mean for
    /// its command. Anything else that goes wrong fails the connection for good.
    @discardableResult
    func run(
        _ command: Command, timeout: Duration? = nil, onResponse: (Response) throws -> Void = { _ in }
    ) async throws -> TaggedResponse.State {
        try await exchange(timeout: timeout ?? limits.command, onResponse: onResponse) { tag in
            try await self.outbound.write(.part(.tagged(TaggedCommand(tag: tag, command: command))))
        }
    }

    /// APPEND of one message with the given flags. The message is sent as one literal.
    func append(_ message: Data, to mailbox: MailboxName, flags: [Flag]) async throws -> TaggedResponse.State
    {
        try await exchange(timeout: limits.command, onResponse: { _ in }) { tag in
            let options = AppendOptions(flagList: flags)
            let parts: [AppendCommand] = [
                .start(tag: tag, appendingTo: mailbox),
                .beginMessage(
                    message: AppendMessage(options: options, data: AppendData(byteCount: message.count))),
                .messageBytes(ByteBuffer(bytes: message)),
                .endMessage,
                .finish,
            ]
            for part in parts { try await self.outbound.write(.part(.append(part))) }
        }
    }

    private func exchange(
        timeout: Duration, onResponse: (Response) throws -> Void,
        send: @Sendable (Command.Tag) async throws -> Void
    ) async throws -> TaggedResponse.State {
        try inbox.checkUsable()
        guard let tag = Command.Tag("A\(nextTag.add(1, ordering: .relaxed).oldValue)") else {
            throw IMAPFailure.noAnswer(code: "BAD_TAG")
        }
        // The deadline covers the write as well: a server that stops reading must not hold us.
        let deadline = Task { [inbox] in
            try await Task.sleep(for: timeout)
            inbox.fail(.noAnswer(code: "TIMEOUT"))
        }
        defer { deadline.cancel() }
        do {
            try await send(tag)
        } catch {
            let failure = IMAPFailure.noAnswer(code: Self.code(for: error, fallback: "WRITE_FAILED"))
            inbox.fail(failure)
            // The first failure is the one that explains it (a timeout, say).
            throw inbox.failure ?? failure
        }
        while true {
            let response = try await inbox.next()
            switch response {
            case .tagged(let tagged) where tagged.tag == tag:
                return tagged.state
            case .tagged:
                // An answer to a command we did not send: the two sides are out of step.
                inbox.fail(.noAnswer(code: "UNEXPECTED_TAG"))
            case .fatal, .untagged(.conditionalState(.bye)):
                // The server is hanging up. LOGOUT expects this; the caller ignores the failure.
                inbox.fail(.noAnswer(code: "SERVER_BYE"))
            default:
                do {
                    try onResponse(response)
                } catch {
                    // The caller could not accept what the server sent (too much, say): what is
                    // still on the wire belongs to a command nobody is reading.
                    inbox.fail(.noAnswer(code: Self.code(for: error, fallback: "BAD_RESPONSE")))
                    throw error
                }
            }
        }
    }

    /// Says goodbye if the connection still works. Never throws: the socket is closed either way.
    func logout() async {
        guard inbox.failure == nil else { return }
        _ = try? await run(.logout, timeout: limits.logout)
    }

    private func withDeadline<Result: Sendable>(
        _ timeout: Duration, _ work: @Sendable () async throws -> Result
    ) async throws -> Result {
        let deadline = Task { [inbox] in
            try await Task.sleep(for: timeout)
            inbox.fail(.noAnswer(code: "TIMEOUT"))
        }
        defer { deadline.cancel() }
        return try await work()
    }

    /// Responses that have arrived and not been read yet, and whether the connection has failed.
    final class Inbox: Sendable {
        private struct State {
            var responses: [Response] = []
            var head = 0
            var bytes = 0
            var failure: IMAPFailure?
            var waiter: CheckedContinuation<Void, Never>?
        }

        private let state = Mutex(State())
        private let limit: Int
        private let onFailure: @Sendable () -> Void

        init(limit: Int, onFailure: @escaping @Sendable () -> Void) {
            self.limit = limit
            self.onFailure = onFailure
        }

        var failure: IMAPFailure? { state.withLock { $0.failure } }

        func checkUsable() throws {
            if let failure { throw failure }
        }

        func deliver(_ response: Response) {
            let (waiter, failed) = state.withLock { state -> (CheckedContinuation<Void, Never>?, Bool) in
                guard state.failure == nil else { return (nil, false) }
                if case .fetch(.streamingBytes(let bytes)) = response { state.bytes += bytes.readableBytes }
                state.responses.append(response)
                // A server that sends faster than it is read, or more than was asked for.
                var failed = false
                if state.bytes > limit || state.responses.count - state.head > 1_000_000 {
                    state.failure = .noAnswer(code: "RESPONSE_TOO_LARGE")
                    state.responses = []
                    state.head = 0
                    failed = true
                }
                defer { state.waiter = nil }
                return (state.waiter, failed)
            }
            if failed { onFailure() }
            waiter?.resume()
        }

        /// Fails the connection for good. The first failure wins: it is the one that explains it.
        func fail(_ failure: IMAPFailure) {
            let (waiter, first) = state.withLock { state -> (CheckedContinuation<Void, Never>?, Bool) in
                let first = state.failure == nil
                if first {
                    state.failure = failure
                    state.responses = []
                    state.head = 0
                }
                defer { state.waiter = nil }
                return (state.waiter, first)
            }
            if first { onFailure() }
            waiter?.resume()
        }

        /// The next response, waiting for one if need be. Only one task reads at a time.
        func next() async throws -> Response {
            while true {
                let ready = try state.withLock { state -> Response? in
                    if let failure = state.failure { throw failure }
                    guard state.head < state.responses.count else { return nil }
                    let response = state.responses[state.head]
                    state.head += 1
                    if case .fetch(.streamingBytes(let bytes)) = response {
                        state.bytes -= bytes.readableBytes
                    }
                    if state.head == state.responses.count {
                        state.responses.removeAll(keepingCapacity: true)
                        state.head = 0
                    }
                    return response
                }
                if let ready { return ready }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let resumeNow = state.withLock { state -> Bool in
                            if state.failure != nil || state.head < state.responses.count { return true }
                            state.waiter = continuation
                            return false
                        }
                        if resumeNow { continuation.resume() }
                    }
                } onCancel: {
                    fail(.noAnswer(code: "CANCELLED"))
                }
            }
        }
    }
}
