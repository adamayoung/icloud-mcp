import DAVKit
import Foundation
import Hummingbird
import ICloudCore
import ICloudMail
import JSONKit
import Logging
import MCPToolKit
import OAuthServer
import ServerSupport
import ServiceLifecycle
import UnixSignals

/// The HTTP edge of the server and the only target that may import the HTTP framework: settings, the
/// MCP endpoint, sign-in routes and shutdown. Until cutover the TypeScript server in `src/` is the one
/// in production, and this one is deployed to staging only.
@main
enum App {
    static let name = "icloud-mcp"

    static func main() async {
        let environment = ProcessInfo.processInfo.environment
        let config: ServerConfig
        do {
            config = try ServerConfig(environment: environment)
        } catch {
            ServerLogger().error("cannot start", ["reason": .string(error.message)])
            exit(1)
        }

        let logger = ServerLogger(level: config.logLevel)
        LoggingSystem.bootstrap { FrameworkLog(logger: logger, label: $0) }
        do {
            try await serve(config, environment, logger)
        } catch {
            logger.error("server error", ["error": ServerLogger.label(error)])
            exit(1)
        }
        logger.info("stopped")
    }

    /// Serves until SIGTERM or SIGINT, then finishes open requests, for up to five seconds.
    private static func serve(
        _ config: ServerConfig, _ environment: [String: String], _ logger: ServerLogger
    ) async throws {
        let transport = HTTPClientTransport()
        defer { try? await transport.shutdown() }
        let icloud = ICloudEndpoints.forServer(environment: environment)
        let endpoints = try makeEndpoints(
            config,
            verifier: MailLoginCheck(mail: ICloudMailConnector(endpoints: icloud)),
            registry: ToolRegistry(toolModules(endpoints: icloud, transport: transport)),
            logger: logger
        )
        let application = Application(
            responder: endpoints,
            // Closes connections nobody is using. A tool call that takes long doesn't count as idle. The
            // time is longer than proxies keep theirs, so one is not closed just as it is used again.
            server: .http1(configuration: .init(idleTimeout: .seconds(75))),
            configuration: ApplicationConfiguration(address: .hostname(config.host, port: config.port)),
            onServerRunning: { _ in
                logger.info(
                    "icloud-mcp listening",
                    [
                        "host": .string(config.host), "port": .int(config.port),
                        "version": .string(ServerVersion.current),
                        "hostCheck": .bool(!config.allowedHosts.isEmpty),
                        "appleIdAllowlist": .bool(!config.allowedAppleIDs.isEmpty),
                    ])
            }
        )
        var group = ServiceGroupConfiguration(
            services: [application],
            gracefulShutdownSignals: [.sigterm, .sigint],
            logger: Logger(label: "lifecycle")
        )
        group.maximumGracefulShutdownDuration = .seconds(5)
        try await ServiceGroup(configuration: group).run()
    }
}

/// Puts the server together from its settings.
func makeEndpoints(
    _ config: ServerConfig,
    verifier: any CredentialVerifying,
    registry: ToolRegistry,
    logger: ServerLogger
) throws -> Endpoints {
    let limiter = FailedAuthLimiter(limit: config.authFailureLimit, window: config.authFailureWindow)
    let callLimiter = ToolCallLimiter(windows: config.callWindows)
    let signIn = try config.signIn.map {
        SignIn(
            server: try OAuthServer(
                configuration: $0.oauth,
                verifier: verifier,
                // The same counters as /mcp, so guesses can't be spread over the two.
                failureLimiter: SignInFailures(limiter: limiter),
                attemptLimiter: SignInAttempts(limiter: callLimiter),
                logger: SignInLog(logger: logger)
            ))
    }
    return Endpoints(
        commit: config.commit,
        trustedProxy: config.trustedProxy,
        hostCheck: HostCheck(allowed: config.allowedHosts),
        mcp: MCPEndpoint(
            registry: registry,
            authenticator: Authenticator(
                limiter: limiter, allowedAppleIDs: config.allowedAppleIDs, signIn: signIn, logger: logger),
            callLimiter: callLimiter,
            // Keyed from the token key when there is one, so confirm tokens survive a restart.
            confirmer: try WriteConfirmer(rootKey: config.signIn?.tokenKey),
            logger: logger
        ),
        signIn: signIn,
        logger: logger
    )
}
