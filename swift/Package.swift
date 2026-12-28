// swift-tools-version: 6.2
import PackageDescription

// The Swift port of the iCloud MCP server, built beside the TypeScript code until cutover.
//
// Targets are grouped in layers. A target may depend on targets in the layers below it, never on
// its own layer or above. The one exception is inside the MCP layer, where the four tool targets
// use MCPToolKit. `Tests/BoundaryTests` holds the same table and fails when a source file imports
// something its target is not allowed to see, so change both together and say why in the PR.

// Set by scripts/check.sh and CI so warnings fail the build there but not while editing.
let strict = Context.environment["ICLOUD_MCP_STRICT"] == "1"

let settings: [SwiftSetting] =
    [
        .enableUpcomingFeature("ExistentialAny"),
        .enableUpcomingFeature("InternalImportsByDefault"),
        .enableUpcomingFeature("MemberImportVisibility"),
    ] + (strict ? [.treatAllWarnings(as: .error)] : [])

/// A library target with its own test target, `<name>Tests`.
func library(
    _ name: String,
    _ dependencies: [Target.Dependency] = [],
    tests: [Target.Dependency] = [],
    linking: [LinkerSetting] = []
) -> [Target] {
    [
        .target(
            name: name, dependencies: dependencies, swiftSettings: settings, linkerSettings: linking),
        .testTarget(
            name: "\(name)Tests",
            dependencies: [.target(name: name), "TestSupport"] + tests,
            swiftSettings: settings
        ),
    ]
}

let crypto = Target.Dependency.product(name: "Crypto", package: "swift-crypto")
let mcpSDK = Target.Dependency.product(name: "MCP", package: "swift-sdk")

// MARK: Layer 1, shared libraries. No MCP, no HTTP server.

let shared: [Target] =
    // Credentials that redact themselves, error types, the *.icloud.com host rule.
    library("ICloudCore")
    // WebDAV client used by calendar and contacts.
    + library(
        "DAVKit",
        [
            "ICloudCore",
            .product(name: "AsyncHTTPClient", package: "async-http-client"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
        ],
        tests: [
            "DAVTestSupport",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
        ]
    )
    // iCalendar and vCard content-line parser and serialiser.
    + library("ContentLineKit")
    // Dates, durations, time zones and recurrence rules. Foundation only.
    + library("ICalRecurrence")
    // HTML to readable text, for mail bodies and HTML attachments.
    + library("HTMLText")
    // Bytes to text by charset label, for mail bodies and text attachments.
    // iconv is part of glibc but a library of its own on a Mac.
    + library("Charsets", linking: [.linkedLibrary("iconv", .when(platforms: [.macOS]))])
    // One JSON value type that keeps the order of keys, and its text as JavaScript writes it.
    + library("JSONKit")
    // Token sealer, limiters, JSON line logger, audit log.
    + library("ServerSupport", ["JSONKit", crypto], tests: ["JSONKit"])

// MARK: Layer 2, iCloud modules. Plain Swift APIs that know nothing about MCP or each other.

let iCloud: [Target] =
    // The IMAP client is ours, on Apple's IMAP parser and encoder: it can send only the commands
    // the mail rules allow, and there is no SMTP code anywhere in the package.
    library(
        "ICloudMail",
        [
            "ICloudCore", "HTMLText", "Charsets",
            .product(name: "NIOIMAP", package: "swift-nio-imap"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
            // The IMAP parser hands out its parameter lists as ordered dictionaries.
            .product(name: "OrderedCollections", package: "swift-collections"),
        ]
    )
    + library(
        "ICloudCalendar",
        [
            "ICloudCore", "DAVKit", "ContentLineKit", "ICalRecurrence", crypto,
            // For a subscribed calendar's feed, which is fetched without credentials.
            .product(name: "AsyncHTTPClient", package: "async-http-client"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
        ],
        tests: ["DAVTestSupport", "DAVKit", "ICloudCore"]
    )
    + library(
        "ICloudContacts",
        ["ICloudCore", "DAVKit", "ContentLineKit", "JSONKit"],
        tests: ["DAVTestSupport"]
    )
    // Turns attachment bytes into images, text and PDF text.
    + library(
        "AttachmentContent",
        ["HTMLText", "Charsets", .product(name: "Subprocess", package: "swift-subprocess")]
    )

// MARK: Layer 3, MCP tools and sign-in. No HTTP framework.

let toolTests: [Target.Dependency] = ["ICloudCore", "JSONKit", "MCPToolKit", "ToolTestSupport"]

let mcp: [Target] =
    // Tool registry, argument validation, confirmWrite, audit labels.
    library(
        "MCPToolKit", ["ICloudCore", "JSONKit", "ServerSupport", crypto, mcpSDK],
        tests: ["ICloudCore", "JSONKit", "ServerSupport", "ToolTestSupport"]
    )
    // Sign-in logic and tokens. Takes the credential check as a protocol, so it never sees mail.
    + library("OAuthServer", ["ICloudCore", "ServerSupport"])
    + library(
        "MailTools",
        ["MCPToolKit", "JSONKit", "ICloudCore", "ICloudMail", "AttachmentContent"],
        tests: toolTests
    )
    + library(
        "CalendarTools",
        ["MCPToolKit", "JSONKit", "ICloudCore", "ICloudCalendar", "AttachmentContent"],
        tests: toolTests + ["ICloudCalendar", "AttachmentContent", "DAVKit", "DAVTestSupport"]
    )
    + library(
        "ContactsTools",
        ["MCPToolKit", "JSONKit", "ICloudCore", "ICloudContacts"],
        tests: toolTests + ["DAVKit", "DAVTestSupport"]
    )
    // Tools that span areas: changes feed, identity, diagnostics.
    + library(
        "AccountTools",
        [
            "MCPToolKit", "JSONKit", "ServerSupport", "ICloudCore", "ICloudMail", "ICloudCalendar",
            "ICloudContacts", "CZlib",
        ],
        tests: toolTests + ["ICloudMail", "ICloudCalendar", "ICloudContacts"]
    )
    // The system's zlib, for the changes feed's cursors.
    + [.systemLibrary(name: "CZlib", pkgConfig: "zlib", providers: [.apt(["zlib1g-dev"])])]

// MARK: Layer 4, the HTTP edge. The only target that may import the HTTP framework.

let app: [Target] = [
    .executableTarget(
        name: "App",
        dependencies: [
            "ICloudCore", "DAVKit", "JSONKit", "ServerSupport", "ICloudMail", "ICloudCalendar",
            "ICloudContacts", "MCPToolKit", "OAuthServer", "MailTools", "CalendarTools", "ContactsTools",
            "AccountTools",
            .product(name: "Hummingbird", package: "hummingbird"),
            .product(name: "HTTPTypes", package: "swift-http-types"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            .product(name: "UnixSignals", package: "swift-service-lifecycle"),
            mcpSDK,
        ],
        swiftSettings: settings
    ),
    .testTarget(
        name: "AppTests",
        dependencies: [
            "App", "ICloudCore", "ICloudMail", "JSONKit", "MCPToolKit", "OAuthServer", "ServerSupport",
            "TestSupport",
            crypto,
            .product(name: "Hummingbird", package: "hummingbird"),
            .product(name: "HummingbirdTesting", package: "hummingbird"),
            .product(name: "HTTPTypes", package: "swift-http-types"),
            .product(name: "NIOCore", package: "swift-nio"),
        ],
        swiftSettings: settings
    ),
]

// MARK: Test-only targets. Never part of the server image, which copies the `icloud-mcp` binary only.

let testOnly: [Target] = [
    // Helpers shared by the test targets, such as the path of the repo's test/fixtures folder.
    .target(name: "TestSupport", path: "Tests/TestSupport", swiftSettings: settings),
    // A fake iCloud for the DAV transport seam, shared by the DAV, calendar and contacts tests.
    .target(
        name: "DAVTestSupport",
        dependencies: ["DAVKit", "ICloudCore", "TestSupport"],
        path: "Tests/DAVTestSupport",
        swiftSettings: settings
    ),
    // Calls tools without HTTP, and the golden tools/list, for the tests of the tool targets.
    .target(
        name: "ToolTestSupport",
        dependencies: ["ICloudCore", "JSONKit", "MCPToolKit", "ServerSupport", "TestSupport"],
        path: "Tests/ToolTestSupport",
        swiftSettings: settings
    ),
    // Answers one JSON request per line so the Node runner can diff the two implementations.
    .executableTarget(
        name: "ParityRunner",
        dependencies: [
            "ICloudCore", "DAVKit", "ContentLineKit", "ICalRecurrence", "HTMLText", "JSONKit",
            "ICloudMail", "ICloudCalendar", "ICloudContacts", "AttachmentContent",
        ],
        swiftSettings: settings
    ),
    // Compares the recurrence engine with ical.js.
    .executableTarget(name: "RecurParity", dependencies: ["ICalRecurrence"], swiftSettings: settings),
    // Runs the stored comparison cases through RecurParity, so `swift test` needs no Node.
    .testTarget(
        name: "RecurParityTests",
        dependencies: ["RecurParity", "TestSupport"],
        swiftSettings: settings
    ),
    .testTarget(name: "BoundaryTests", dependencies: ["TestSupport"], swiftSettings: settings),
]

let package = Package(
    name: "icloud-mcp",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "icloud-mcp", targets: ["App"]),
        .executable(name: "parity-runner", targets: ["ParityRunner"]),
        .executable(name: "recur-parity", targets: ["RecurParity"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.30.0"),
        // Still pre-1.0, so pinned exactly.
        .package(url: "https://github.com/apple/swift-nio-imap.git", exact: "0.5.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.1"),
        .package(url: "https://github.com/apple/swift-collections.git", from: "1.7.8"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.4.0"),
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", from: "1.0.3"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.18.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.13.0"),
    ],
    targets: shared + iCloud + mcp + app + testOnly
)
