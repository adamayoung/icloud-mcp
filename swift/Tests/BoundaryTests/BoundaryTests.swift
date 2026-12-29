import Foundation
import TestSupport
import Testing

/// Holds the module boundaries by reading the imports of every source file.
///
/// SwiftPM only stops a target importing a module that was never built, so an undeclared import
/// can compile by accident. This table is the rule: a target's sources may import the targets
/// listed for it and nothing else from this package. It mirrors `Package.swift`. Changing a row
/// changes the architecture, so keep the rule when a test fails rather than widening the row.
enum Boundaries {
    static let shared: [String: Set<String>] = [
        "ICloudCore": [],
        "DAVKit": ["ICloudCore"],
        "ContentLineKit": [],
        "ICalRecurrence": [],
        "HTMLText": [],
        "Charsets": [],
        "JSONKit": [],
        "ServerSupport": ["JSONKit"],
    ]

    static let iCloud: [String: Set<String>] = [
        "ICloudMail": ["ICloudCore", "HTMLText", "Charsets"],
        "ICloudCalendar": ["ICloudCore", "DAVKit", "ContentLineKit", "ICalRecurrence"],
        "ICloudContacts": ["ICloudCore", "DAVKit", "ContentLineKit", "JSONKit"],
        "AttachmentContent": ["HTMLText", "Charsets"],
    ]

    static let mcp: [String: Set<String>] = [
        "MCPToolKit": ["ICloudCore", "JSONKit", "ServerSupport"],
        "OAuthServer": ["ICloudCore", "ServerSupport"],
        "MailTools": ["MCPToolKit", "JSONKit", "ICloudCore", "ICloudMail", "AttachmentContent"],
        "CalendarTools": ["MCPToolKit", "JSONKit", "ICloudCore", "ICloudCalendar", "AttachmentContent"],
        "ContactsTools": ["MCPToolKit", "JSONKit", "ICloudCore", "ICloudContacts"],
        "AccountTools": [
            "MCPToolKit", "JSONKit", "ServerSupport", "ICloudCore", "ICloudMail", "ICloudCalendar",
            "ICloudContacts",
        ],
    ]

    static let app: [String: Set<String>] = [
        "App": [
            "ICloudCore", "DAVKit", "JSONKit", "ServerSupport", "ICloudMail", "ICloudCalendar",
            "ICloudContacts", "MCPToolKit", "OAuthServer", "MailTools", "CalendarTools", "ContactsTools",
            "AccountTools",
        ]
    ]

    /// Executables for the comparison tests. They are separate products and never in the server image.
    static let testOnly: [String: Set<String>] = [
        "ParityRunner": [
            "ICloudCore", "DAVKit", "ContentLineKit", "ICalRecurrence", "HTMLText", "JSONKit",
            "ICloudMail", "ICloudCalendar", "ICloudContacts", "AttachmentContent",
        ],
        "RecurParity": ["ICalRecurrence"],
    ]

    static let all = shared.merging(iCloud) { a, _ in a }
        .merging(mcp) { a, _ in a }
        .merging(app) { a, _ in a }
        .merging(testOnly) { a, _ in a }

    /// The MCP SDK's module. Tools are written against MCPToolKit, so only it and the HTTP edge see it.
    static let mcpSDK = "MCP"
    static let mayImportMCPSDK: Set<String> = ["MCPToolKit", "App"]

    /// The HTTP framework's modules start with this. Only `App` may import them.
    static let httpFrameworkPrefix = "Hummingbird"

    /// Targets whose sources may import nothing but Foundation, and `Synchronization` from the
    /// standard library for `Mutex` (a time zone caches its expanded changes behind one).
    static let foundationOnly: Set<String> = ["ICalRecurrence"]
    static let foundationModules: Set<String> = ["Foundation", "FoundationEssentials", "Synchronization"]

    /// Targets that may write to stdout, because that is how the Node runner reads them.
    static let mayPrint: Set<String> = ["ParityRunner", "RecurParity"]
}

struct SourceFile {
    let target: String
    let path: String
    let text: String

    /// Module names in the file's import statements, whatever access level or attribute they carry.
    var imports: [String] {
        let pattern =
            /^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?import\s+(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?(\w+)/
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            (try? pattern.firstMatch(in: line)).map { String($0.output.1) }
        }
    }

    static func all() throws -> [SourceFile] {
        let root = RepoPaths.sources.standardizedFileURL
        let enumerator = try #require(
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var files: [SourceFile] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = url.standardizedFileURL.path.dropFirst(root.path.count)
                .trimmingCharacters(in: ["/"])
            let target = String(relative.prefix { $0 != "/" })
            files.append(
                SourceFile(target: target, path: relative, text: try String(contentsOf: url, encoding: .utf8))
            )
        }
        return files
    }
}

@Suite struct BoundaryTests {
    let files: [SourceFile]

    init() throws {
        files = try SourceFile.all()
    }

    @Test func everySourceFolderIsAKnownTarget() {
        let folders = Set(files.map(\.target))
        #expect(folders == Set(Boundaries.all.keys))
    }

    @Test func targetsOnlyImportWhatTheirLayerAllows() {
        for file in files {
            let allowed = Boundaries.all[file.target] ?? []
            for module in file.imports where Boundaries.all.keys.contains(module) {
                #expect(
                    allowed.contains(module),
                    "\(file.path) imports \(module), which \(file.target) may not use")
            }
        }
    }

    @Test func iCloudModulesDoNotKnowEachOther() {
        let areas: Set<String> = ["ICloudMail", "ICloudCalendar", "ICloudContacts"]
        for area in areas {
            let allowed = Boundaries.all[area] ?? []
            #expect(allowed.isDisjoint(with: areas), "\(area) must not depend on another iCloud module")
        }
    }

    @Test func layersOnlyLookDown() {
        let below: [(layer: [String: Set<String>], mayUse: Set<String>)] = [
            (Boundaries.iCloud, Set(Boundaries.shared.keys)),
            // Inside the MCP layer the tool targets use the helper beside them.
            (Boundaries.mcp, Set(Boundaries.shared.keys).union(Boundaries.iCloud.keys).union(["MCPToolKit"])),
        ]
        for (layer, mayUse) in below {
            for (target, dependencies) in layer {
                #expect(dependencies.isSubset(of: mayUse), "\(target) depends on its own layer or one above")
            }
        }
        // Sign-in takes the credential check as a protocol, so it never depends on an iCloud module.
        #expect(Boundaries.mcp["OAuthServer"]?.isSubset(of: Set(Boundaries.shared.keys)) == true)
        #expect(Boundaries.mcp["MCPToolKit"]?.isSubset(of: Set(Boundaries.shared.keys)) == true)
    }

    @Test func onlyTheHTTPEdgeImportsTheHTTPFramework() {
        for file in files where file.target != "App" {
            for module in file.imports {
                #expect(
                    !module.hasPrefix(Boundaries.httpFrameworkPrefix),
                    "\(file.path) imports \(module); only App may import the HTTP framework"
                )
            }
        }
    }

    @Test func onlyTheToolkitAndTheHTTPEdgeImportTheMCPSDK() {
        for file in files where !Boundaries.mayImportMCPSDK.contains(file.target) {
            #expect(
                !file.imports.contains(Boundaries.mcpSDK),
                "\(file.path) imports the MCP SDK, which \(file.target) may not use"
            )
        }
    }

    @Test func foundationOnlyTargetsImportNothingElse() {
        for file in files where Boundaries.foundationOnly.contains(file.target) {
            for module in file.imports {
                #expect(
                    Boundaries.foundationModules.contains(module),
                    "\(file.path) imports \(module); \(file.target) may import Foundation only"
                )
            }
        }
    }

    /// What a caller can do next is worded by the layer that has the tools (`MailAdvice.tools` and
    /// its siblings), so a module below them works the same under another front end.
    @Test func modulesBelowTheToolsNameNoTool() {
        let toolName = /\b(?:mail|calendar|contacts|account)_[a-z]+_[a-z_]+/
        let below = Set(Boundaries.shared.keys).union(Boundaries.iCloud.keys)
        for file in files where below.contains(file.target) {
            #expect(
                !file.text.contains(toolName),
                "\(file.path) names an MCP tool; put the wording in the tool target's advice")
        }
    }

    /// The server logs through its logger only, as the TypeScript `no-console` lint rule required.
    @Test func serverCodeNeverPrints() {
        let call = /(?:^|[^\w.])(?:print|debugPrint|dump)\(/
        for file in files where !Boundaries.mayPrint.contains(file.target) {
            #expect(!file.text.contains(call), "\(file.path) prints; use the logger")
        }
    }

    @Test func importsAreReadWithTheirModifiers() {
        let file = SourceFile(
            target: "X",
            path: "X/X.swift",
            text: """
                import Foundation
                public import ICloudCore
                @testable import App
                @preconcurrency internal import MCP
                import struct DAVKit.Client
                // import Hummingbird
                """
        )
        #expect(file.imports == ["Foundation", "ICloudCore", "App", "MCP", "DAVKit"])
    }
}
