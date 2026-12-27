import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization
import Testing

/// A small HTTP server on the loopback address, for testing the real transport.
final class LocalServer: Sendable {
    private let channel: any Channel
    private let seen: Seen

    final class Seen: Sendable {
        let paths = Mutex<[String]>([])
        let authorizations = Mutex<[String]>([])
    }

    var port: Int { channel.localAddress?.port ?? 0 }
    var paths: [String] { seen.paths.withLock { $0 } }
    var authorizations: [String] { seen.authorizations.withLock { $0 } }

    func url(_ path: String) throws -> URL {
        try #require(URL(string: "http://127.0.0.1:\(port)\(path)"))
    }

    private init(channel: any Channel, seen: Seen) {
        self.channel = channel
        self.seen = seen
    }

    static func start() async throws -> LocalServer {
        let seen = Seen()
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(Handler(seen: seen))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        return LocalServer(channel: channel, seen: seen)
    }

    func stop() async throws {
        try await channel.close()
    }

    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        private let seen: Seen
        private var head: HTTPRequestHead?
        private var body = ""

        init(seen: Seen) {
            self.seen = seen
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                self.head = head
                body = ""
            case .body(let buffer):
                body += String(buffer: buffer)
            case .end:
                guard let head else { return }
                seen.paths.withLock { $0.append(head.uri) }
                if let value = head.headers.first(name: "authorization") {
                    seen.authorizations.withLock { $0.append(value) }
                }
                respond(to: head, context: context)
            }
        }

        private func respond(to head: HTTPRequestHead, context: ChannelHandlerContext) {
            let path = head.uri.split(separator: "?").first.map(String.init) ?? head.uri
            switch path {
            case "/redirect":
                send(context, .found, ["location": "/echo"], "")
            case "/away":
                let port = head.uri.split(separator: "=").last.map(String.init) ?? "1"
                send(context, .temporaryRedirect, ["location": "http://127.0.0.1:\(port)/echo"], "")
            case "/echo":
                let depth = head.headers.first(name: "depth") ?? "-"
                let text = "\(head.method.rawValue) \(head.uri) depth=\(depth) body=\(body)"
                let answer = head.method == .PROPFIND ? "<multistatus xmlns=\"DAV:\"/>" : text
                send(context, .multiStatus, ["etag": "\"e1\""], answer)
            case "/big":
                send(context, .ok, [:], String(repeating: "x", count: 5000))
            case "/chunked":
                let headers = HTTPHeaders([("transfer-encoding", "chunked")])
                context.write(
                    wrapOutboundOut(.head(.init(version: .http1_1, status: .ok, headers: headers))),
                    promise: nil)
                let chunk = ByteBuffer(string: String(repeating: "y", count: 5000))
                context.write(wrapOutboundOut(.body(.byteBuffer(chunk))), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            case "/slow":
                break  // Never answers.
            default:
                send(context, .notFound, [:], "")
            }
        }

        private func send(
            _ context: ChannelHandlerContext,
            _ status: HTTPResponseStatus,
            _ extra: [String: String],
            _ text: String
        ) {
            var headers = HTTPHeaders()
            for (name, value) in extra { headers.add(name: name, value: value) }
            headers.add(name: "content-length", value: "\(text.utf8.count)")
            context.write(
                wrapOutboundOut(.head(.init(version: .http1_1, status: status, headers: headers))),
                promise: nil)
            context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: text)))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        }
    }
}
